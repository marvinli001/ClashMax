@testable import ClashMax
import XCTest

final class TunRuntimeInspectorTests: XCTestCase {
  func testSuggestedRepairTargetsOnlyTheFailedSubsystem() {
    func check(_ id: String, _ status: TunDiagnosticStatus = .warn) -> TunDiagnosticCheck {
      TunDiagnosticCheck(id: id, title: id, status: status, message: "Test")
    }

    XCTAssertEqual(check("system-dns").suggestedRepair, .systemDNS)
    for id in ["interface", "default-route", "route-exclude", "dns-hijack"] {
      XCTAssertEqual(check(id).suggestedRepair, .routing)
      XCTAssertEqual(check(id, .fail).suggestedRepair, .routing)
    }
    for id in ["controller", "helper-pid", "external-tcp", "external-udp", "system-proxy"] {
      XCTAssertNil(check(id).suggestedRepair, "This fault does not justify a TUN routing restart: \(id)")
    }
    for status in [TunDiagnosticStatus.pass, .info, .skipped] {
      XCTAssertNil(check("default-route", status).suggestedRepair)
      XCTAssertNil(check("system-dns", status).suggestedRepair)
    }
  }

  func testInspectorReportsPassingDataPlaneChecks() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
      "/usr/sbin/netstat -rn": "Destination Gateway Flags Netif\n10/8 link#1 UCS en0\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
      "/usr/bin/curl -sS -o /dev/null -w %{http_code} --max-time 5 https://www.gstatic.com/generate_204": "204",
      "/usr/bin/dig @1.1.1.1 +time=2 +tries=1 +short example.com A": "93.184.216.34\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)
    let snapshot = await inspector.inspect(configuration(routeExcludes: ["10.0.0.0/8"]))

    XCTAssertEqual(snapshot.check(id: "controller")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "helper-pid")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "interface")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "route-exclude")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "system-dns")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "external-tcp")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "external-udp")?.status, .pass)
    XCTAssertEqual(snapshot.overallStatus, .pass)
    XCTAssertFalse(runner.commands.contains { $0.contains("cp.cloudflare.com") })
  }

  func testInspectorWarnsAndFailsWhenDataPlaneEvidenceIsMissing() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "en0: flags=8863<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: en0\n",
      "/usr/sbin/netstat -rn": "Destination Gateway Flags Netif\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "142.250.191.68\n",
      "/usr/bin/curl -sS -o /dev/null -w %{http_code} --max-time 5 https://www.gstatic.com/generate_204": "000",
      "/usr/bin/dig @1.1.1.1 +time=2 +tries=1 +short example.com A": "",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner, dnsProbeRetryDelay: 0)
    let snapshot = await inspector.inspect(configuration(
      helperPID: nil,
      routeExcludes: ["10.0.0.0/8"],
      systemDNSState: .applyFailed("networksetup failed")
    ))

    XCTAssertEqual(snapshot.check(id: "helper-pid")?.status, .fail)
    XCTAssertEqual(snapshot.check(id: "interface")?.status, .fail)
    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .warn)
    XCTAssertEqual(snapshot.check(id: "route-exclude")?.status, .warn)
    XCTAssertEqual(snapshot.check(id: "system-dns")?.status, .fail)
    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.status, .warn)
    XCTAssertEqual(snapshot.check(id: "external-tcp")?.status, .fail)
    XCTAssertEqual(snapshot.check(id: "external-udp")?.status, .fail)
    XCTAssertEqual(snapshot.overallStatus, .fail)
  }

  /// The probe name is one nobody lists under `fake-ip-filter`. `www.gstatic.com` — the old probe —
  /// is in `geosite:connectivity-check`, which profiles filter routinely, so a working hijack still
  /// answered with Google's real address and the check (a repairable-routing check) sent the repair
  /// path off to restart the helper and then stop TUN.
  func testDNSHijackProbeUsesANameNoFakeIPFilterLists() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner, dnsProbeRetryDelay: 0)

    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(TunRuntimeInspector.dnsHijackProbeHost, "clashmax-dns-hijack-probe.invalid")
    XCTAssertFalse(runner.commands.contains { $0.contains("www.gstatic.com A") })
    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.detail, "clashmax-dns-hijack-probe.invalid → 198.18.0.42")
  }

  /// A real resolver has no record for the probe name, so "no answer" is the un-hijacked shape,
  /// not a broken command. Both shapes are one warning that names what was expected.
  func testDNSHijackWarnsWithTheProbeEvidenceWhenARealResolverAnswers() async {
    for (output, expectedDetail) in [
      ("", "clashmax-dns-hijack-probe.invalid → no answer (expected a fake IP in 198.18.0.1/16)"),
      ("142.250.191.68\n", "clashmax-dns-hijack-probe.invalid → 142.250.191.68 (expected a fake IP in 198.18.0.1/16)"),
    ] {
      let runner = RecordingCommandRunner(outputs: [
        "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
        "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
        "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
        "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": output,
      ])
      let inspector = TunRuntimeInspector(commandRunner: runner, dnsProbeRetryDelay: 0)

      let snapshot = await inspector.inspect(configuration(includeExternal: false))

      let check = snapshot.check(id: "dns-hijack")
      XCTAssertEqual(check?.status, .warn)
      XCTAssertEqual(
        check?.message,
        "DNS queries are not being hijacked: the probe was answered by a real resolver instead of Mihomo."
      )
      XCTAssertEqual(check?.detail, expectedDetail)
    }
  }

  /// The first probe runs the instant the helper reports the tunnel up, before the route and DNS
  /// override are always live; a second look after a pause absorbs that window.
  func testDNSHijackProbeRetriesOnceBeforeReportingAWarning() async {
    let runner = SequencedRecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": [#"{"version":"v1.19.24"}"#],
      "/sbin/ifconfig": ["utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n"],
      "/sbin/route -n get 1.1.1.1": ["route to: 1.1.1.1\ninterface: utun1024\n"],
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": ["", "198.18.0.7\n"],
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner, dnsProbeRetryDelay: 0.01)

    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.status, .pass)
    XCTAssertEqual(
      runner.commands.filter { $0.contains("clashmax-dns-hijack-probe.invalid") }.count,
      2
    )
  }

  func testInspectorSkipsExternalProbesWhenDisabled() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)
    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "external-tcp")?.status, .skipped)
    XCTAssertEqual(snapshot.check(id: "external-udp")?.status, .skipped)
    XCTAssertFalse(runner.commands.contains { $0.contains("generate_204") })
    XCTAssertFalse(runner.commands.contains { $0.contains("@1.1.1.1") })
  }

  func testExternalTCPReportsHTTPStatusInsteadOfCommandFailure() async {
    let runner = splitRouteRunner(routeInterface: "utun1024", externalTCPOutput: "503", fallbackTCPOutput: "504")
    let snapshot = await TunRuntimeInspector(commandRunner: runner).inspect(configuration())

    XCTAssertEqual(snapshot.check(id: "external-tcp")?.status, .fail)
    XCTAssertEqual(snapshot.check(id: "external-tcp")?.message, "www.gstatic.com → HTTP 503\ncp.cloudflare.com → HTTP 504")
    XCTAssertEqual(snapshot.check(id: "external-udp")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "controller")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "dns-hijack")?.status, .pass)
  }

  func testExternalTCPFallbackKeepsTLSFailureAndConfirmsSplitRoute() async {
    let runner = PrimaryTLSFailureRunner(otherCommands: splitRouteRunner(routeInterface: "en0"))
    let snapshot = await TunRuntimeInspector(commandRunner: runner).inspect(configuration())

    let tcp = snapshot.check(id: "external-tcp")
    XCTAssertEqual(tcp?.status, .pass)
    XCTAssertTrue(tcp?.message.contains("www.gstatic.com → curl: (35)") == true)
    XCTAssertTrue(tcp?.message.contains("cp.cloudflare.com → HTTP 204") == true)
    XCTAssertFalse(tcp?.message.contains("sample-credential") == true)
    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .info)
    XCTAssertNil(snapshot.primaryIssue)
  }

  func testControllerProbeUsesBearerAuthAndFailsWhenControllerResponseIsMissing() async {
    let runner = RecordingCommandRunner(outputs: [
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)

    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "controller")?.status, .fail)
    XCTAssertTrue(runner.commands.contains("/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version"))
  }

  func testControllerProbeKeepsTheSecretOutOfItsDisplayDescription() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)

    _ = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertTrue(
      runner.displayCommands.contains(
        "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer <redacted> http://127.0.0.1:9097/version"
      ),
      runner.displayCommands.joined(separator: "\n")
    )
    XCTAssertFalse(
      runner.displayCommands.contains { $0.contains("Bearer secret") },
      "the controller probe's display description still carries the API secret"
    )
  }

  func testRouteExcludeOnlyMatchesDestinationColumnAndPrefix() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun1024\n",
      "/usr/sbin/netstat -rn": """
      Destination        Gateway            Flags        Netif
      default            10.0.0.1           UGScg        utun1024
      192.168.0/24       link#10            UCS          en0
      """,
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)

    let snapshot = await inspector.inspect(configuration(routeExcludes: ["10.0.0.0/8"], includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "route-exclude")?.status, .warn)
  }

  func testRouteProbeWarnsWhenTrafficUsesADifferentUtunDevice() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: utun999\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)

    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .warn)
    XCTAssertEqual(snapshot.check(id: "default-route")?.title, "TUN Route")
    XCTAssertEqual(
      snapshot.check(id: "default-route")?.message,
      "Route to 1.1.1.1 is not using the configured TUN device."
    )
  }

  func testRouteProbeSkipsAddressesCoveredByRouteExcludes() async {
    let runner = RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/usr/sbin/netstat -rn": "Destination Gateway Flags Netif\n0/0 link#1 UCS en0\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
    ])
    let inspector = TunRuntimeInspector(commandRunner: runner)

    let snapshot = await inspector.inspect(configuration(
      routeExcludes: ["0.0.0.0/0"],
      includeExternal: false
    ))

    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .skipped)
    XCTAssertFalse(runner.commands.contains { $0.hasPrefix("/sbin/route -n get ") })
  }

  func testSystemProxyWarnsWhenMacOSStillPointsAtAPortTheRuntimeDoesNotServe() async {
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "utun1024"))

    let snapshot = await inspector.inspect(configuration(
      includeExternal: false,
      systemProxyState: .entries([
        LocalSystemProxyEntry(service: "Wi-Fi", kind: "HTTP", host: "127.0.0.1", port: 17_890),
        LocalSystemProxyEntry(service: "Wi-Fi", kind: "HTTPS", host: "127.0.0.1", port: 17_890),
      ]),
      servedLocalProxyPorts: [7890]
    ))

    let check = snapshot.check(id: "system-proxy")
    XCTAssertEqual(check?.status, .warn)
    XCTAssertEqual(check?.title, "System Proxy")
    XCTAssertEqual(
      check?.message,
      "System Proxy still sends apps to 127.0.0.1:17890, which no ClashMax runtime is listening on."
    )
    XCTAssertEqual(check?.detail, "Wi-Fi HTTP → 127.0.0.1:17890, Wi-Fi HTTPS → 127.0.0.1:17890")
    XCTAssertEqual(snapshot.primaryIssue?.id, "system-proxy")
  }

  func testSystemProxyPassesWhenTheEnabledProxyIsTheRunningMixedPort() async {
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "utun1024"))

    let snapshot = await inspector.inspect(configuration(
      includeExternal: false,
      systemProxyState: .entries([
        LocalSystemProxyEntry(service: "Wi-Fi", kind: "HTTP", host: "127.0.0.1", port: 7890),
      ]),
      servedLocalProxyPorts: [7890]
    ))

    XCTAssertEqual(snapshot.check(id: "system-proxy")?.status, .pass)
    XCTAssertEqual(snapshot.check(id: "system-proxy")?.detail, "Wi-Fi HTTP → 127.0.0.1:7890")
  }

  func testSystemProxyPassesWhenNoLocalProxyIsSet() async {
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "utun1024"))

    let snapshot = await inspector.inspect(configuration(
      includeExternal: false,
      systemProxyState: .entries([]),
      servedLocalProxyPorts: [7890]
    ))

    XCTAssertEqual(snapshot.check(id: "system-proxy")?.status, .pass)
    XCTAssertEqual(
      snapshot.check(id: "system-proxy")?.message,
      "No local System Proxy is set while TUN handles routing."
    )
  }

  func testSystemProxyStaysOutOfTheFaultCountsWhenTheLiveStateIsUnknown() async {
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "utun1024"))

    let unsampled = await inspector.inspect(configuration(includeExternal: false))
    XCTAssertEqual(unsampled.check(id: "system-proxy")?.status, .skipped)
    XCTAssertEqual(unsampled.warnCount, 0)

    let unreadable = await inspector.inspect(configuration(
      includeExternal: false,
      systemProxyState: .unavailable("networksetup timed out")
    ))
    XCTAssertEqual(unreadable.check(id: "system-proxy")?.status, .skipped)
    XCTAssertEqual(unreadable.check(id: "system-proxy")?.detail, "networksetup timed out")
    XCTAssertEqual(unreadable.warnCount, 0)
    XCTAssertNil(unreadable.primaryIssue)
  }

  func testRouteWarningDowngradesToInfoWhenLiveProbesStillReachTheNetwork() async {
    // The split-route shape from issue #19: TUN is up and carrying traffic, but the route to a
    // public address still resolves through the physical interface.
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "en0"))

    let snapshot = await inspector.inspect(configuration())

    let route = snapshot.check(id: "default-route")
    XCTAssertEqual(route?.status, .info)
    XCTAssertEqual(
      route?.message,
      "Route to 1.1.1.1 is not using the configured TUN device. Live TCP and UDP probes still reached the network, so traffic is flowing."
    )
    // The original evidence survives the downgrade — the reader still sees which interface
    // the route landed on.
    XCTAssertEqual(route?.detail, "interface: en0 · external TCP and UDP probes passed")
    XCTAssertNil(snapshot.primaryIssue)
    XCTAssertEqual(snapshot.overallStatus, .pass)
    XCTAssertEqual(snapshot.infoCount, 1)
    XCTAssertTrue(snapshot.summaryLabel.hasSuffix("0 warn / 0 fail / 1 info"), snapshot.summaryLabel)
  }

  func testRouteWarningStaysAWarningWhenALiveProbeFails() async {
    let runner = splitRouteRunner(
      routeInterface: "en0",
      externalUDPOutput: ""
    )
    let inspector = TunRuntimeInspector(commandRunner: runner)

    let snapshot = await inspector.inspect(configuration())

    // Nothing confirmed the data plane, so the route warning keeps its weight and the failing
    // probe is what the user is told about first.
    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .warn)
    XCTAssertEqual(snapshot.infoCount, 0)
    XCTAssertEqual(snapshot.check(id: "external-udp")?.status, .fail)
    XCTAssertEqual(snapshot.primaryIssue?.id, "external-udp")
  }

  func testRouteWarningIsNotDowngradedWhenExternalProbesAreSkipped() async {
    let inspector = TunRuntimeInspector(commandRunner: splitRouteRunner(routeInterface: "en0"))

    let snapshot = await inspector.inspect(configuration(includeExternal: false))

    XCTAssertEqual(snapshot.check(id: "default-route")?.status, .warn)
  }

  /// A runtime whose TUN device is up while the route to a public address resolves through
  /// `routeInterface`. Every other probe reports a healthy runtime.
  private func splitRouteRunner(
    routeInterface: String,
    externalTCPOutput: String = "204",
    fallbackTCPOutput: String = "204",
    externalUDPOutput: String = "93.184.216.34\n"
  ) -> RecordingCommandRunner {
    RecordingCommandRunner(outputs: [
      "/usr/bin/curl -fsS --max-time 2 -H Authorization: Bearer secret http://127.0.0.1:9097/version": #"{"version":"v1.19.24"}"#,
      "/sbin/ifconfig": "utun1024: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n",
      "/sbin/route -n get 1.1.1.1": "route to: 1.1.1.1\ninterface: \(routeInterface)\n",
      "/usr/bin/dig +time=2 +tries=1 +short clashmax-dns-hijack-probe.invalid A": "198.18.0.42\n",
      "/usr/bin/curl -sS -o /dev/null -w %{http_code} --max-time 5 https://www.gstatic.com/generate_204": externalTCPOutput,
      "/usr/bin/curl -sS -o /dev/null -w %{http_code} --max-time 5 https://cp.cloudflare.com/generate_204": fallbackTCPOutput,
      "/usr/bin/dig @1.1.1.1 +time=2 +tries=1 +short example.com A": externalUDPOutput,
    ])
  }

  private func configuration(
    helperPID: Int? = 123,
    routeExcludes: [String] = [],
    systemDNSState: SystemDNSOverrideState = .applied(serviceCount: 2),
    includeExternal: Bool = true,
    systemProxyState: LocalSystemProxyObservation = .notSampled,
    servedLocalProxyPorts: Set<Int> = []
  ) -> TunRuntimeInspectionConfiguration {
    TunRuntimeInspectionConfiguration(
      api: CoreAPIEndpoint(host: "127.0.0.1", port: 9097, secret: "secret"),
      tunSettings: TunSettings(
        stack: .mixed,
        device: "utun1024",
        autoRoute: true,
        strictRoute: false,
        autoDetectInterface: true,
        dnsHijack: ["any:53"],
        mtu: 1500,
        routeExcludeAddresses: routeExcludes,
        dnsFakeIPEnabled: true,
        fakeIPRange: "198.18.0.1/16",
        systemDNSOverrideEnabled: true,
        systemDNSServers: ["114.114.114.114"]
      ),
      helperPID: helperPID,
      systemDNSState: systemDNSState,
      systemProxyState: systemProxyState,
      servedLocalProxyPorts: servedLocalProxyPorts,
      includeExternal: includeExternal
    )
  }
}

private struct PrimaryTLSFailureRunner: CommandRunning {
  let otherCommands: RecordingCommandRunner

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    if arguments.last == AppConstants.defaultDelayTestURL.absoluteString {
      throw NSError(
        domain: "ClashMax.CommandRunner", code: 35,
        userInfo: [NSLocalizedDescriptionKey: "curl: (35) SSL_ERROR_SYSCALL\nAuthorization: Bearer sample-credential"]
      )
    }
    return try await otherCommands.run(executable, arguments)
  }
}
