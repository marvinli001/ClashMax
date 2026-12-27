@testable import ClashMax
import XCTest
import Yams

final class ConfigNormalizerTests: XCTestCase {
  func testManualSocksEndpointBuildsRuntimeConfigWithoutReadingSource() throws {
    let endpointID = UUID(uuidString: "91000000-0000-0000-0000-000000000001")!
    var options = RuntimeConfigOptions.default
    options.manualProxyEndpoint = ResolvedOutboundProxyEndpoint(
      endpoint: OutboundProxyEndpoint(
        id: endpointID,
        name: "Manual SOCKS",
        kind: .socks5,
        host: "manual.example",
        port: 1080,
        authentication: OutboundProxyAuthentication(username: "alice"),
        socks5Options: OutboundProxySOCKS5Options(udpEnabled: true)
      ),
      password: "manual-secret"
    )

    let output = try ConfigNormalizer().runtimeConfig(
      from: "this is deliberately invalid YAML: [",
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let proxies = try XCTUnwrap(yaml["proxies"] as? [[String: Any]])
    let proxy = try XCTUnwrap(proxies.first)
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let expectedName = "__clashmax_outbound_91000000000000000000000000000001"

    XCTAssertEqual(proxies.count, 1)
    XCTAssertEqual(proxy["name"] as? String, expectedName)
    XCTAssertEqual(proxy["type"] as? String, "socks5")
    XCTAssertEqual(proxy["server"] as? String, "manual.example")
    XCTAssertEqual(proxy["port"] as? Int, 1080)
    XCTAssertEqual(proxy["username"] as? String, "alice")
    XCTAssertEqual(proxy["password"] as? String, "manual-secret")
    XCTAssertEqual(proxy["udp"] as? Bool, true)
    XCTAssertEqual(groups.count, 1)
    XCTAssertEqual(groups[0]["name"] as? String, "Proxy")
    XCTAssertEqual(groups[0]["type"] as? String, "select")
    XCTAssertEqual(groups[0]["proxies"] as? [String], [expectedName])
    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN,localhost,DIRECT",
        "DOMAIN-SUFFIX,local,DIRECT",
        "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
        "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
        "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
        "IP-CIDR6,::1/128,DIRECT,no-resolve",
        "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
        "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
        "MATCH,Proxy",
      ]
    )
  }

  func testUpstreamEndpointInjectsExplicitNodeAndProviderRouting() throws {
    let endpointID = UUID(uuidString: "92000000-0000-0000-0000-000000000001")!
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = ResolvedOutboundProxyEndpoint(
      endpoint: OutboundProxyEndpoint(
        id: endpointID,
        name: "Upstream HTTP",
        kind: .http,
        host: "upstream.example",
        port: 8080
      ),
      password: nil
    )
    let source = """
    proxies:
      - name: Chained
        type: ss
        server: node.example
        port: 443
        cipher: aes-128-gcm
        password: node-secret
      - name: DIRECT
        type: direct
    proxy-providers:
      remote-nodes:
        type: http
        url: https://provider.example/nodes.yaml
        path: ./providers/nodes.yaml
    rule-providers:
      remote-rules:
        type: http
        behavior: classical
        url: https://provider.example/rules.yaml
        path: ./providers/rules.yaml
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Chained, DIRECT]
    rules:
      - MATCH,Proxy
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let proxies = try XCTUnwrap(yaml["proxies"] as? [[String: Any]])
    let injectedName = "__clashmax_outbound_92000000000000000000000000000001"
    let chained = try XCTUnwrap(proxies.first { $0["name"] as? String == "Chained" })
    let direct = try XCTUnwrap(proxies.first { $0["name"] as? String == "DIRECT" })
    let injected = try XCTUnwrap(proxies.first { $0["name"] as? String == injectedName })
    let proxyProviders = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let remoteNodes = try XCTUnwrap(proxyProviders["remote-nodes"] as? [String: Any])
    let nodeOverride = try XCTUnwrap(remoteNodes["override"] as? [String: Any])
    let ruleProviders = try XCTUnwrap(yaml["rule-providers"] as? [String: Any])
    let remoteRules = try XCTUnwrap(ruleProviders["remote-rules"] as? [String: Any])

    XCTAssertEqual(chained["dialer-proxy"] as? String, injectedName)
    XCTAssertNil(direct["dialer-proxy"])
    XCTAssertEqual(injected["type"] as? String, "http")
    XCTAssertEqual(injected["server"] as? String, "upstream.example")
    XCTAssertEqual(injected["port"] as? Int, 8080)
    XCTAssertEqual(nodeOverride["dialer-proxy"] as? String, injectedName)
    XCTAssertEqual(remoteNodes["proxy"] as? String, injectedName)
    XCTAssertEqual(remoteRules["proxy"] as? String, injectedName)
  }

  func testManualAndUpstreamEndpointsChainOnlyManualNode() throws {
    let manual = outboundEndpoint(
      id: "93000000-0000-0000-0000-000000000001",
      kind: .socks5,
      host: "manual.example",
      port: 1080,
      udpEnabled: true
    )
    let upstream = outboundEndpoint(
      id: "93000000-0000-0000-0000-000000000002",
      kind: .http,
      host: "upstream.example",
      port: 8080
    )
    var options = RuntimeConfigOptions.default
    options.manualProxyEndpoint = manual
    options.upstreamProxyEndpoint = upstream

    let output = try ConfigNormalizer().runtimeConfig(
      from: "invalid source must stay unread: [",
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let proxies = try XCTUnwrap(yaml["proxies"] as? [[String: Any]])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let manualName = "__clashmax_outbound_93000000000000000000000000000001"
    let upstreamName = "__clashmax_outbound_93000000000000000000000000000002"
    let manualProxy = try XCTUnwrap(proxies.first { $0["name"] as? String == manualName })
    let upstreamProxy = try XCTUnwrap(proxies.first { $0["name"] as? String == upstreamName })

    XCTAssertEqual(proxies.count, 2)
    XCTAssertEqual(manualProxy["dialer-proxy"] as? String, upstreamName)
    XCTAssertNil(upstreamProxy["dialer-proxy"])
    XCTAssertEqual(groups.first?["proxies"] as? [String], [manualName])
  }

  func testUpstreamTransformRejectsExistingDialerIntroducedByRuntimeMerge() {
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "94000000-0000-0000-0000-000000000001",
      kind: .http,
      host: "upstream.example",
      port: 8080
    )
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      proxy-providers:
        merged-provider:
          type: file
          path: ./providers/merged.yaml
          override:
            dialer-proxy: ExistingChain
      """
    )

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: outboundBaseConfig,
        overrides: .defaultForLaunch(secret: "controller-secret"),
        options: options
      )
    ) { error in
      XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("dialer-proxy"))
    }
  }

  func testUpstreamTransformRejectsReservedNameConflictWithoutLeakingPassword() {
    let endpointID = "95000000-0000-0000-0000-000000000001"
    let generatedName = "__clashmax_outbound_95000000000000000000000000000001"
    let endpointPassword = "never-leak-upstream-password"
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: endpointID,
      kind: .http,
      host: "upstream.example",
      port: 8080,
      username: "alice",
      password: endpointPassword
    )
    let conflictingSources = [
      """
      proxies:
        - name: \(generatedName)
          type: ss
          server: conflict.example
          port: 443
          cipher: aes-128-gcm
          password: profile-secret
      proxy-groups:
        - name: Proxy
          type: select
          proxies: [\(generatedName)]
      rules:
        - MATCH,Proxy
      """,
      """
      proxies:
        - { name: Node, type: direct }
      proxy-groups:
        - name: \(generatedName)
          type: select
          proxies: [Node]
      rules:
        - MATCH,\(generatedName)
      """,
      """
      proxies:
        - { name: Node, type: direct }
      proxy-providers:
        \(generatedName):
          type: file
          path: ./providers/conflict.yaml
      proxy-groups:
        - name: Proxy
          type: select
          proxies: [Node]
      rules:
        - MATCH,Proxy
      """,
    ]

    for source in conflictingSources {
      XCTAssertThrowsError(
        try ConfigNormalizer().runtimeConfig(
          from: source,
          overrides: .defaultForLaunch(secret: "controller-secret"),
          options: options
        )
      ) { error in
        let message = String(describing: error)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("reserved"))
        XCTAssertFalse(message.contains(endpointPassword))
      }
    }
  }

  func testManualAndUpstreamCannotUseSameEndpoint() {
    let endpoint = outboundEndpoint(
      id: "96000000-0000-0000-0000-000000000001",
      kind: .socks5,
      host: "same.example",
      port: 1080,
      udpEnabled: true
    )
    var options = RuntimeConfigOptions.default
    options.manualProxyEndpoint = endpoint
    options.upstreamProxyEndpoint = endpoint

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "ignored: [",
        overrides: .defaultForLaunch(secret: "controller-secret"),
        options: options
      )
    ) { error in
      XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("same"))
    }
  }

  func testAuthenticatedEndpointRequiresResolvedSecret() {
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "97000000-0000-0000-0000-000000000001",
      kind: .http,
      host: "upstream.example",
      port: 8080,
      username: "alice",
      password: nil
    )

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: outboundBaseConfig,
        overrides: .defaultForLaunch(secret: "controller-secret"),
        options: options
      )
    ) { error in
      XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("secret"))
    }
  }

  func testEndpointCannotTargetRuntimeMixedPortThroughLoopback() {
    let loopbackHosts = ["localhost", "127.0.0.1", "127.42.0.9", "::1", "0:0:0:0:0:0:0:1"]
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
    overrides.mixedPort = 7890

    for (index, host) in loopbackHosts.enumerated() {
      var options = RuntimeConfigOptions.default
      options.upstreamProxyEndpoint = outboundEndpoint(
        id: String(format: "98000000-0000-0000-0000-%012d", index + 1),
        kind: .http,
        host: host,
        port: overrides.mixedPort
      )

      XCTAssertThrowsError(
        try ConfigNormalizer().runtimeConfig(
          from: outboundBaseConfig,
          overrides: overrides,
          options: options
        ),
        "Expected \(host) to be rejected"
      ) { error in
        XCTAssertTrue(String(describing: error).localizedCaseInsensitiveContains("loopback"))
      }
    }
  }

  func testUpstreamDomainAddsOnlyProxyDNSBootstrapPolicy() throws {
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "99000000-0000-0000-0000-000000000001",
      kind: .socks5,
      host: "Upstream.Example",
      port: 1080,
      udpEnabled: true
    )
    let source = """
    proxies:
      - name: Node
        type: ss
        server: node.example
        port: 443
        cipher: aes-128-gcm
        password: profile-secret
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Node]
    dns:
      enable: true
      nameserver: [1.1.1.1]
      nameserver-policy:
        "+.ordinary.example": 8.8.8.8
      proxy-server-nameserver: []
      proxy-server-nameserver-policy:
        existing.example: 9.9.9.9
    rules:
      - MATCH,Proxy
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let nameserverPolicy = try XCTUnwrap(dns["nameserver-policy"] as? [String: Any])
    let proxyPolicy = try XCTUnwrap(dns["proxy-server-nameserver-policy"] as? [String: Any])

    XCTAssertEqual(dns["nameserver"] as? [String], ["1.1.1.1"])
    XCTAssertEqual(nameserverPolicy["+.ordinary.example"] as? String, "8.8.8.8")
    XCTAssertEqual(proxyPolicy["existing.example"] as? String, "9.9.9.9")
    XCTAssertEqual(proxyPolicy["Upstream.Example"] as? String, "system")
    XCTAssertFalse((dns["proxy-server-nameserver"] as? [String])?.isEmpty ?? true)
  }

  func testTCPOnlyOutboundPrependsUDPRejectAfterRuleOverlaysForTunAndNE() throws {
    for useNetworkExtension in [false, true] {
      var options = RuntimeConfigOptions.default
      options.upstreamProxyEndpoint = outboundEndpoint(
        id: useNetworkExtension
          ? "9A000000-0000-0000-0000-000000000002"
          : "9A000000-0000-0000-0000-000000000001",
        kind: .http,
        host: "upstream.example",
        port: 8080
      )
      if useNetworkExtension {
        options.networkExtensionRoutingSettings = .default
      }
      var overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
      overrides.tunEnabled = !useNetworkExtension
      overrides.ruleOverlay = RuleOverlaySettings(
        enabled: true,
        prependRules: [
          ManagedRuleOverlayRule(
            kind: .domainSuffix,
            value: "managed.example",
            policy: "DIRECT"
          ),
        ]
      )

      let output = try ConfigNormalizer().runtimeConfig(
        from: outboundBaseConfig,
        overrides: overrides,
        options: options
      )
      let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
      let rules = try XCTUnwrap(yaml["rules"] as? [String])

      XCTAssertEqual(rules.first, "NETWORK,UDP,REJECT")
      XCTAssertEqual(rules.dropFirst().first, "DOMAIN-SUFFIX,managed.example,DIRECT")
    }
  }

  func testTCPOnlyOutboundRejectsGlobalAndDirectPacketCapture() {
    for mode in [RunMode.global, .direct] {
      var options = RuntimeConfigOptions.default
      options.upstreamProxyEndpoint = outboundEndpoint(
        id: mode == .global
          ? "9B000000-0000-0000-0000-000000000001"
          : "9B000000-0000-0000-0000-000000000002",
        kind: .http,
        host: "upstream.example",
        port: 8080
      )
      var overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
      overrides.mode = mode
      overrides.tunEnabled = true

      XCTAssertThrowsError(
        try ConfigNormalizer().runtimeConfig(
          from: outboundBaseConfig,
          overrides: overrides,
          options: options
        )
      ) { error in
        let message = String(describing: error)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("udp"))
        XCTAssertTrue(message.localizedCaseInsensitiveContains(mode.rawValue))
      }
    }
  }

  func testTCPOnlyOutboundDoesNotInjectUDPRejectWithoutPacketCapture() throws {
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "9C000000-0000-0000-0000-000000000001",
      kind: .http,
      host: "upstream.example",
      port: 8080
    )

    let output = try ConfigNormalizer().runtimeConfig(
      from: outboundBaseConfig,
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let rules = try XCTUnwrap(yaml["rules"] as? [String])

    XCTAssertFalse(rules.contains("NETWORK,UDP,REJECT"))
  }

  func testUDPCapableSocksEndpointDoesNotInjectUDPRejectDuringCapture() throws {
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "9D000000-0000-0000-0000-000000000001",
      kind: .socks5,
      host: "upstream.example",
      port: 1080,
      udpEnabled: true
    )
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
    overrides.tunEnabled = true

    let output = try ConfigNormalizer().runtimeConfig(
      from: outboundBaseConfig,
      overrides: overrides,
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let rules = try XCTUnwrap(yaml["rules"] as? [String])

    XCTAssertFalse(rules.contains("NETWORK,UDP,REJECT"))
  }

  func testUpstreamSkipsBuiltInProxyTypesAndPreservesProviderFields() throws {
    let upstreamName = "__clashmax_outbound_9e000000000000000000000000000001"
    var options = RuntimeConfigOptions.default
    options.upstreamProxyEndpoint = outboundEndpoint(
      id: "9E000000-0000-0000-0000-000000000001",
      kind: .socks5,
      host: "upstream.example",
      port: 1080,
      udpEnabled: true
    )
    let source = """
    proxies:
      - { name: Network, type: ss, server: node.example, port: 443, cipher: aes-128-gcm, password: profile-secret }
      - { name: Direct, type: direct }
      - { name: Reject, type: reject }
      - { name: RejectDrop, type: reject-drop }
      - { name: DNS, type: dns }
      - { name: Pass, type: pass }
      - { name: Compatible, type: compatible }
    proxy-providers:
      HTTP:
        type: http
        url: https://provider.example/nodes.yaml
        path: ./providers/http.yaml
        override:
          additional-prefix: "[HTTP] "
      File:
        type: file
        path: ./providers/file.yaml
    rule-providers:
      HTTP:
        type: http
        behavior: classical
        url: https://provider.example/rules.yaml
        path: ./rules/http.yaml
      File:
        type: file
        behavior: classical
        path: ./rules/file.yaml
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Network, Direct]
    rules:
      - MATCH,Proxy
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "controller-secret"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let proxies = try XCTUnwrap(yaml["proxies"] as? [[String: Any]])
    let network = try XCTUnwrap(proxies.first { $0["name"] as? String == "Network" })
    let builtIns = proxies.filter {
      ["Direct", "Reject", "RejectDrop", "DNS", "Pass", "Compatible"]
        .contains($0["name"] as? String ?? "")
    }
    let proxyProviders = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let httpProvider = try XCTUnwrap(proxyProviders["HTTP"] as? [String: Any])
    let fileProvider = try XCTUnwrap(proxyProviders["File"] as? [String: Any])
    let httpOverride = try XCTUnwrap(httpProvider["override"] as? [String: Any])
    let fileOverride = try XCTUnwrap(fileProvider["override"] as? [String: Any])
    let ruleProviders = try XCTUnwrap(yaml["rule-providers"] as? [String: Any])
    let httpRules = try XCTUnwrap(ruleProviders["HTTP"] as? [String: Any])
    let fileRules = try XCTUnwrap(ruleProviders["File"] as? [String: Any])

    XCTAssertEqual(network["dialer-proxy"] as? String, upstreamName)
    XCTAssertTrue(builtIns.allSatisfy { $0["dialer-proxy"] == nil })
    XCTAssertEqual(httpOverride["additional-prefix"] as? String, "[HTTP] ")
    XCTAssertEqual(httpOverride["dialer-proxy"] as? String, upstreamName)
    XCTAssertEqual(fileOverride["dialer-proxy"] as? String, upstreamName)
    XCTAssertEqual(httpProvider["proxy"] as? String, upstreamName)
    XCTAssertNil(fileProvider["proxy"])
    XCTAssertEqual(httpRules["proxy"] as? String, upstreamName)
    XCTAssertNil(fileRules["proxy"])
  }

  func testNilOutboundEndpointsPreserveExistingRuntimeBehavior() throws {
    let overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
    let defaultOutput = try ConfigNormalizer().runtimeConfig(
      from: outboundBaseConfig,
      overrides: overrides
    )
    var explicitNilOptions = RuntimeConfigOptions.default
    explicitNilOptions.manualProxyEndpoint = nil
    explicitNilOptions.upstreamProxyEndpoint = nil
    let explicitNilOutput = try ConfigNormalizer().runtimeConfig(
      from: outboundBaseConfig,
      overrides: overrides,
      options: explicitNilOptions
    )

    XCTAssertEqual(explicitNilOutput, defaultOutput)
    XCTAssertFalse(explicitNilOutput.contains("__clashmax_outbound_"))
    XCTAssertFalse(explicitNilOutput.contains("dialer-proxy"))
  }

  func testRuntimeConfigPreservesUnknownFieldsAndAppliesSafeOverrides() throws {
    let source = """
    mixed-port: 7000
    mode: global
    custom-field:
      nested: kept
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [DIRECT]
    tun:
      enable: false
      auto-redirect: true
    """

    let overrides = RuntimeOverrides(
      mixedPort: 7890,
      externalControllerHost: "127.0.0.1",
      externalControllerPort: 9097,
      secret: "secret-token",
      allowLan: false,
      ipv6Enabled: true,
      mode: .rule,
      logLevel: "info",
      dnsEnabled: true,
      tunEnabled: true
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
    XCTAssertEqual(yaml["secret"] as? String, "secret-token")
    XCTAssertEqual(yaml["ipv6"] as? Bool, true)
    XCTAssertEqual(yaml["mode"] as? String, "rule")
    XCTAssertEqual((yaml["custom-field"] as? [String: Any])?["nested"] as? String, "kept")

    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    XCTAssertEqual(tun["enable"] as? Bool, true)
    XCTAssertEqual(tun["stack"] as? String, "mixed")
    XCTAssertEqual(tun["auto-route"] as? Bool, true)
    XCTAssertEqual(tun["auto-detect-interface"] as? Bool, true)
    XCTAssertNil(tun["route-exclude-address"])
    XCTAssertNil(tun["auto-redirect"])
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["ipv6"] as? Bool, true)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertEqual(dns["nameserver"] as? [String], ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"])
    XCTAssertEqual(dns["fallback"] as? [String], ["tls://8.8.4.4", "tls://1.1.1.1"])
    XCTAssertTrue((dns["fake-ip-filter"] as? [String])?.contains("*.lan") == true)
    XCTAssertTrue((dns["fake-ip-filter"] as? [String])?.contains("captive.apple.com") == true)
  }

  func testInvalidYamlProducesReadableError() {
    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "not: [valid", overrides: .defaultForLaunch())) { error in
      XCTAssertTrue(String(describing: error).contains("YAML"))
    }
  }

  func testTunSettingsAreAppliedOnlyWhenTunIsEnabled() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    tun:
      enable: false
      stack: system
      auto-redirect: true
      route-exclude-address: [10.0.0.0/8]
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings = TunSettings(
      stack: .gvisor,
      device: "utun9",
      autoRoute: false,
      strictRoute: true,
      autoDetectInterface: false,
      dnsHijack: ["any:53"],
      mtu: 1400,
      routeExcludeAddresses: [" 192.168.0.0/16 ", "10.0.0.0/8"]
    )

    let enabledOutput = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let enabledYAML = try XCTUnwrap(Yams.load(yaml: enabledOutput) as? [String: Any])
    let enabledTun = try XCTUnwrap(enabledYAML["tun"] as? [String: Any])
    let enabledDNS = try XCTUnwrap(enabledYAML["dns"] as? [String: Any])

    XCTAssertEqual(enabledTun["enable"] as? Bool, true)
    XCTAssertEqual(enabledTun["stack"] as? String, "gvisor")
    XCTAssertEqual(enabledTun["device"] as? String, "utun9")
    XCTAssertEqual(enabledTun["auto-route"] as? Bool, false)
    XCTAssertEqual(enabledTun["strict-route"] as? Bool, true)
    XCTAssertEqual(enabledTun["auto-detect-interface"] as? Bool, false)
    XCTAssertEqual(enabledTun["dns-hijack"] as? [String], ["any:53"])
    XCTAssertEqual(enabledTun["mtu"] as? Int, 1400)
    XCTAssertEqual(enabledTun["route-exclude-address"] as? [String], ["10.0.0.0/8", "192.168.0.0/16"])
    XCTAssertNil(enabledTun["auto-redirect"])
    XCTAssertEqual(enabledDNS["enable"] as? Bool, true)
    XCTAssertEqual(enabledDNS["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(enabledDNS["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertEqual(enabledDNS["nameserver"] as? [String], ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"])
    XCTAssertEqual(enabledDNS["fallback"] as? [String], ["tls://8.8.4.4", "tls://1.1.1.1"])
    XCTAssertTrue((enabledDNS["fake-ip-filter"] as? [String])?.contains("router.asus.com") == true)

    overrides.tunEnabled = false
    let disabledOutput = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let disabledYAML = try XCTUnwrap(Yams.load(yaml: disabledOutput) as? [String: Any])
    let disabledTun = try XCTUnwrap(disabledYAML["tun"] as? [String: Any])

    XCTAssertEqual(disabledTun["enable"] as? Bool, false)
    XCTAssertEqual(disabledTun["stack"] as? String, "system")
    XCTAssertNil(disabledTun["auto-redirect"])
    XCTAssertNil(disabledYAML["dns"])
  }

  /// Core v1.19.31 added `stack: mips`; its `StackTypeMapping` lower-cases the value, so the raw
  /// value written here must be exactly `mips`, and a stored choice must survive a relaunch.
  func testMipsTunStackIsWrittenVerbatimAndRoundTrips() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.stack = .mips

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])
    XCTAssertEqual(tun["stack"] as? String, "mips")

    let stored = try JSONEncoder().encode(overrides.tunSettings)
    XCTAssertEqual(try JSONDecoder().decode(TunSettings.self, from: stored).stack, .mips)
  }

  func testMipsTunWritesTypedCongestionController() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.stack = .mips

    for controller in TunCongestionController.allCases {
      overrides.tunSettings.congestionController = controller
      let output = try ConfigNormalizer().runtimeConfig(from: Self.minimalProfileSource, overrides: overrides)
      let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
      let tun = try XCTUnwrap(root["tun"] as? [String: Any])
      XCTAssertEqual(tun["congestion-controller"] as? String, controller.rawValue)
    }
  }

  func testOtherTunStacksDoNotWriteStoredCongestionController() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.congestionController = .bbr

    for stack in [TunStack.mixed, .system, .gvisor] {
      overrides.tunSettings.stack = stack
      let output = try ConfigNormalizer().runtimeConfig(from: Self.minimalProfileSource, overrides: overrides)
      let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
      let tun = try XCTUnwrap(root["tun"] as? [String: Any])
      XCTAssertNil(tun["congestion-controller"], stack.rawValue)
    }
  }

  func testDisabledTunDoesNotWriteStoredCongestionController() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = false
    overrides.tunSettings.stack = .mips
    overrides.tunSettings.congestionController = .bbr

    let output = try ConfigNormalizer().runtimeConfig(from: Self.minimalProfileSource, overrides: overrides)
    let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(root["tun"] as? [String: Any])
    XCTAssertNil(tun["congestion-controller"])
  }

  func testNilTunCongestionControllerLeavesCoreDefaultUnset() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.stack = .mips

    let output = try ConfigNormalizer().runtimeConfig(from: Self.minimalProfileSource, overrides: overrides)
    let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(root["tun"] as? [String: Any])
    XCTAssertNil(tun["congestion-controller"])
  }

  func testTunCongestionControllerPreservesProfileUnlessAMipsOverrideIsSelected() throws {
    let source = Self.minimalProfileSource + "\ntun:\n  congestion-controller: ReNo\n"
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.stack = .mips

    func controllerValue() throws -> String? {
      let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
      let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
      let tun = try XCTUnwrap(root["tun"] as? [String: Any])
      return tun["congestion-controller"] as? String
    }

    XCTAssertEqual(try controllerValue(), "ReNo", "Nil inherits the profile verbatim")
    overrides.tunSettings.congestionController = .bbr
    XCTAssertEqual(try controllerValue(), "bbr")
    overrides.tunSettings.stack = .mixed
    XCTAssertEqual(try controllerValue(), "ReNo", "An inactive Mips setting cannot override the profile")
    overrides.tunSettings.stack = .mips
    overrides.tunEnabled = false
    XCTAssertEqual(try controllerValue(), "ReNo", "Disabled TUN preserves profile fields")
  }

  func testTunCongestionControllerRoundTripsThroughStoredSettings() throws {
    for controller in [nil] + TunCongestionController.allCases.map(Optional.some) {
      var settings = TunSettings.default
      settings.stack = .mips
      settings.congestionController = controller
      let stored = try JSONEncoder().encode(settings)
      XCTAssertEqual(try JSONDecoder().decode(TunSettings.self, from: stored), settings)
    }
  }

  func testTunSettingsDecodeLegacyJSONWithoutCongestionController() throws {
    let legacy = Data(#"{"stack":"mips","device":"utun9","mtu":1400}"#.utf8)
    let decoded = try JSONDecoder().decode(TunSettings.self, from: legacy)
    XCTAssertEqual(decoded.stack, .mips)
    XCTAssertEqual(decoded.device, "utun9")
    XCTAssertEqual(decoded.mtu, 1400)
    XCTAssertNil(decoded.congestionController)
    XCTAssertEqual(try JSONDecoder().decode(TunSettings.self, from: Data("{}".utf8)), .default)
    XCTAssertEqual(TunSettings.default.stack, .mixed, "Default-stack changes require a separate decision")
  }

  func testTunSettingsIgnoreInvalidStoredCongestionControllerWithoutLosingOtherSettings() throws {
    let stored = Data(#"{"stack":"mips","mtu":1400,"congestionController":"bogus"}"#.utf8)
    let decoded = try JSONDecoder().decode(TunSettings.self, from: stored)
    XCTAssertEqual(decoded.stack, .mips)
    XCTAssertEqual(decoded.mtu, 1400)
    XCTAssertNil(decoded.congestionController)
  }

  func testRawYAMLSnippetCanOverrideTypedTunCongestionController() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings.stack = .mips
    overrides.tunSettings.congestionController = .bbr
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [RuntimeSnippet(
      name: "Advanced TUN",
      payload: .rawYAML(RawYAMLPatchSettings(yaml: "tun:\n  congestion-controller: bbr3\n"))
    )]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: overrides,
      options: options
    )
    let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(root["tun"] as? [String: Any])
    XCTAssertEqual(tun["congestion-controller"] as? String, "bbr3")
  }

  private func runtimeTun(
    profileTunYAML: String?,
    tunEnabled: Bool = true,
    systemDNSOverride: Bool,
    rawYAMLPatch: String? = nil
  ) throws -> [String: Any] {
    let source = Self.minimalProfileSource + (profileTunYAML.map { "\ntun:\n\($0)\n" } ?? "")
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = tunEnabled
    overrides.tunSettings.systemDNSOverrideEnabled = systemDNSOverride
    var options = RuntimeConfigOptions.default
    if let rawYAMLPatch {
      options.runtimeSnippets = [RuntimeSnippet(
        name: "Advanced TUN",
        payload: .rawYAML(RawYAMLPatchSettings(yaml: rawYAMLPatch))
      )]
    }
    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides, options: options)
    let root = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    return try XCTUnwrap(root["tun"] as? [String: Any])
  }

  func testTunDNSModeIsPinnedDisabledWhileClashMaxOwnsSystemDNS() throws {
    for profileValue in [nil, "native", "hijack", "disabled", "\"\""] {
      let tun = try runtimeTun(
        profileTunYAML: profileValue.map { "  dns-mode: \($0)" },
        systemDNSOverride: true
      )
      XCTAssertEqual(tun["dns-mode"] as? String, "disabled", String(describing: profileValue))
    }
    XCTAssertTrue(TunSettings.default.systemDNSOverrideEnabled, "The default TUN setup pins disabled")
  }

  func testTunDNSModeKeepsTheProfileValueWhenTheOverrideIsOff() throws {
    for value in ["native", "hijack", "disabled"] {
      let tun = try runtimeTun(profileTunYAML: "  dns-mode: \(value)", systemDNSOverride: false)
      XCTAssertEqual(tun["dns-mode"] as? String, value)
    }
    XCTAssertNil(try runtimeTun(profileTunYAML: nil, systemDNSOverride: false)["dns-mode"], "Unset stays unset")
    XCTAssertEqual(try runtimeTun(profileTunYAML: "  dns-mode: \"\"", systemDNSOverride: false)["dns-mode"] as? String, "")
  }

  func testInvalidTunDNSModeIsRefusedBeforePreflight() throws {
    let cases: [(yaml: String, expected: String)] = [
      ("bogus", #"Invalid TUN dns-mode "bogus": use disabled, native or hijack"#),
      ("Native", #"Invalid TUN dns-mode "Native": Mihomo only accepts the exact lowercase value. Use "native"."#),
      ("HIJACK", #"Use "hijack"."#),
      ("\" native \"", #"Invalid TUN dns-mode " native ": Mihomo only accepts the exact lowercase value. Use "native"."#),
      ("1", #"Invalid TUN dns-mode "1""#),
      ("true", #"Invalid TUN dns-mode "true""#),
    ]
    for (yaml, expected) in cases {
      XCTAssertThrowsError(try runtimeTun(profileTunYAML: "  dns-mode: \(yaml)", systemDNSOverride: false), yaml) { error in
        guard case let ConfigNormalizer.NormalizerError.invalidProfile(message) = error else {
          return XCTFail("Expected invalidProfile, got \(error)")
        }
        XCTAssertTrue(message.contains(expected), "\(yaml): \(message)")
      }
    }
  }

  func testInvalidProfileTunDNSModeIsHarmlessWhenOverriddenOrTunIsOff() throws {
    XCTAssertEqual(
      try runtimeTun(profileTunYAML: "  dns-mode: bogus", systemDNSOverride: true)["dns-mode"] as? String,
      "disabled",
      "The override replaces the profile value before validation"
    )
    let disabledTun = try runtimeTun(profileTunYAML: "  dns-mode: bogus", tunEnabled: false, systemDNSOverride: false)
    XCTAssertEqual(disabledTun["dns-mode"] as? String, "bogus", "A disabled TUN never reads the key")
  }

  func testRawYAMLSnippetTunDNSModeHasTheLastWordAndIsValidated() throws {
    let patched = try runtimeTun(profileTunYAML: nil, systemDNSOverride: true, rawYAMLPatch: "tun:\n  dns-mode: native\n")
    XCTAssertEqual(patched["dns-mode"] as? String, "native")
    XCTAssertThrowsError(
      try runtimeTun(profileTunYAML: nil, systemDNSOverride: true, rawYAMLPatch: "tun:\n  dns-mode: Hijack\n")
    ) { error in
      XCTAssertTrue(String(describing: error).contains(#"Use "hijack"."#), String(describing: error))
    }
  }

  func testTunDNSModeDisplayNamesTheCoreDefault() {
    XCTAssertEqual(TunDNSMode.displayName(forCoreValue: nil), "default")
    XCTAssertEqual(TunDNSMode.displayName(forCoreValue: ""), "default")
    XCTAssertEqual(TunDNSMode.displayName(forCoreValue: "native"), "native")
  }

  func testRuntimeConfigPreservesProfileRouteExcludeAddressWhenTunSettingsAreDefault() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    tun:
      enable: true
      auto-redirect: true
      route-exclude-address:
        - " 10.0.0.0/8 "
        - 10.0.0.0/8
        - 172.16.0.0/12
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])

    XCTAssertEqual(tun["route-exclude-address"] as? [String], ["10.0.0.0/8", "172.16.0.0/12"])
    XCTAssertNil(tun["auto-redirect"])
  }

  func testRuntimeConfigMergesTunDNSOverlayWithoutMutatingSourceProfileFields() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    dns:
      enable: false
      fake-ip-filter:
        - "*.corp"
      nameserver:
        - 8.8.8.8
      hosts:
        router.lan: 192.168.1.1
      nameserver-policy:
        "+.existing-array":
          - https://1.1.1.1/dns-query
          - tls://8.8.8.8
        "+.existing-string": 8.8.4.4
      proxy-server-nameserver-policy:
        "proxy.example.com":
          - 114.114.114.114
          - tls://1.1.1.1
      fallback-filter:
        geoip: false
        geosite: [category-ads-all]
        ipcidr: [10.0.0.0/8]
        domain: ["+.facebook.com"]
    tun:
      enable: false
      auto-redirect: true
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(
        preferH3: false,
        useHosts: false,
        useSystemHosts: true,
        respectRules: true,
        fakeIPFilter: ["*.corp", "*.lan"],
        defaultNameserver: ["223.5.5.5"],
        nameserver: ["8.8.8.8", "https://dns.example/dns-query"],
        fallback: ["1.1.1.1"],
        proxyServerNameserver: ["9.9.9.9"],
        directNameserver: ["223.5.5.5"],
        directNameserverFollowPolicy: true,
        nameserverPolicy: ["+.corp": "system"],
        proxyServerNameserverPolicy: ["www.yournode.com": "114.114.114.114"],
        hosts: ["internal.test": "10.0.0.2"],
        fallbackFilter: TunDNSFallbackFilter(
          geoIP: true,
          geoIPCode: "CN",
          geoSite: ["gfw"],
          ipCIDR: ["240.0.0.0/4"],
          domain: ["+.google.com"]
        )
      )
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["prefer-h3"] as? Bool, false)
    XCTAssertEqual(dns["use-hosts"] as? Bool, false)
    XCTAssertEqual(dns["use-system-hosts"] as? Bool, true)
    XCTAssertEqual(dns["respect-rules"] as? Bool, true)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertEqual(dns["fake-ip-filter"] as? [String], ["*.corp", "*.lan"])
    XCTAssertEqual(dns["default-nameserver"] as? [String], ["223.5.5.5"])
    XCTAssertEqual(dns["nameserver"] as? [String], ["8.8.8.8", "https://dns.example/dns-query"])
    XCTAssertEqual(dns["fallback"] as? [String], ["1.1.1.1"])
    XCTAssertEqual(dns["proxy-server-nameserver"] as? [String], ["9.9.9.9"])
    XCTAssertEqual(dns["direct-nameserver"] as? [String], ["223.5.5.5"])
    XCTAssertEqual(dns["direct-nameserver-follow-policy"] as? Bool, true)
    let nameserverPolicy = try XCTUnwrap(dns["nameserver-policy"] as? [String: Any])
    XCTAssertEqual(nameserverPolicy["+.existing-array"] as? [String], ["https://1.1.1.1/dns-query", "tls://8.8.8.8"])
    XCTAssertEqual(nameserverPolicy["+.existing-string"] as? String, "8.8.4.4")
    XCTAssertEqual(nameserverPolicy["+.corp"] as? String, "system")
    let proxyServerNameserverPolicy = try XCTUnwrap(dns["proxy-server-nameserver-policy"] as? [String: Any])
    XCTAssertEqual(proxyServerNameserverPolicy["proxy.example.com"] as? [String], ["114.114.114.114", "tls://1.1.1.1"])
    XCTAssertEqual(proxyServerNameserverPolicy["www.yournode.com"] as? String, "114.114.114.114")
    XCTAssertEqual((dns["hosts"] as? [String: String])?["router.lan"], "192.168.1.1")
    XCTAssertEqual((dns["hosts"] as? [String: String])?["internal.test"], "10.0.0.2")
    let fallbackFilter = try XCTUnwrap(dns["fallback-filter"] as? [String: Any])
    XCTAssertEqual(fallbackFilter["geoip"] as? Bool, true)
    XCTAssertEqual(fallbackFilter["geoip-code"] as? String, "CN")
    XCTAssertEqual(fallbackFilter["geosite"] as? [String], ["category-ads-all", "gfw"])
    XCTAssertEqual(fallbackFilter["ipcidr"] as? [String], ["10.0.0.0/8", "240.0.0.0/4"])
    XCTAssertEqual(fallbackFilter["domain"] as? [String], ["+.facebook.com", "+.google.com"])
    XCTAssertNil(tun["auto-redirect"])
  }

  func testTunDNSSettingsDecodeLegacyDefaultsForAdvancedFields() throws {
    let decoded = try JSONDecoder().decode(TunDNSSettings.self, from: Data("{}".utf8))

    XCTAssertNil(decoded.preferH3)
    XCTAssertNil(decoded.useHosts)
    XCTAssertNil(decoded.useSystemHosts)
    XCTAssertNil(decoded.respectRules)
    XCTAssertTrue(decoded.defaultNameserver.isEmpty)
    XCTAssertNil(decoded.directNameserverFollowPolicy)
    XCTAssertTrue(decoded.proxyServerNameserverPolicy.isEmpty)
    XCTAssertTrue(decoded.fallbackFilter.isEmpty)
  }

  func testRuntimeConfigCanApplyTunDNSOverlayWithoutFakeIP() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    dns:
      enable: false
      enhanced-mode: redir-host
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dnsFakeIPEnabled: false,
      dns: TunDNSSettings(nameserver: ["1.1.1.1"])
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "redir-host")
    XCTAssertNil(dns["fake-ip-range"])
    XCTAssertEqual(dns["nameserver"] as? [String], ["1.1.1.1"])
  }

  func testRuntimeConfigRejectsInvalidTunRouteExcludeCIDRs() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    tun:
      enable: true
      route-exclude-address: [foo/24]
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN route exclude CIDR: foo/24"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: ["192.168.0.0/33"]
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN route exclude CIDR: 192.168.0.0/33"))
    }
  }

  func testRuntimeConfigRejectsInvalidTunDNSOverlay() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(nameserver: ["bad resolver"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS nameserver: bad resolver"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(
        nameserver: ["999.1.1.1"],
        fallback: ["ftp://dns.example/query"]
      )
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS nameserver: 999.1.1.1"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(nameserver: ["https://999.1.1.1/dns-query"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS nameserver: https://999.1.1.1/dns-query"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(fallback: ["ftp://dns.example/query"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS fallback: ftp://dns.example/query"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(defaultNameserver: ["bad resolver"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS default-nameserver: bad resolver"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(defaultNameserver: ["https://dns.alidns.com/dns-query"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS default-nameserver: https://dns.alidns.com/dns-query"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(proxyServerNameserverPolicy: ["+.corp": "bad resolver"])
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN proxy-server-nameserver policy: +.corp=bad resolver"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(fallbackFilter: TunDNSFallbackFilter(ipCIDR: ["240.0.0.0/33"]))
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS fallback ipcidr: 240.0.0.0/33"))
    }

    overrides.tunSettings = TunSettings(
      stack: .mixed,
      device: "utun1024",
      autoRoute: true,
      strictRoute: false,
      autoDetectInterface: true,
      dnsHijack: ["any:53"],
      mtu: 1500,
      routeExcludeAddresses: [],
      dns: TunDNSSettings(fallbackFilter: TunDNSFallbackFilter(domain: ["bad domain"]))
    )

    XCTAssertThrowsError(try ConfigNormalizer().runtimeConfig(from: "proxies:\n  - name: DIRECT\n    type: direct", overrides: overrides)) { error in
      XCTAssertTrue(String(describing: error).contains("Invalid TUN DNS fallback domain: bad domain"))
    }
  }

  func testRuntimeConfigInjectsNetworkExtensionFakeIPDNS() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    dns:
      enable: false
      fake-ip-filter:
        - "*.corp"
    tun:
      enable: true
      auto-redirect: true
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = false

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: overrides,
      options: RuntimeConfigOptions(networkExtensionRoutingSettings: .default)
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["listen"] as? String, "127.0.0.1:1053")
    XCTAssertEqual(dns["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertNil(dns["use-hosts"])
    XCTAssertNil(dns["use-system-hosts"])
    XCTAssertEqual(dns["fake-ip-filter"] as? [String], ["*.corp"])
    XCTAssertEqual(tun["enable"] as? Bool, false)
    XCTAssertNil(tun["auto-redirect"])
  }

  func testRuntimeConfigCanLeaveNetworkExtensionDNSOnProfileDefaults() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    dns:
      enable: false
      enhanced-mode: redir-host
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.dnsEnabled = nil

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: overrides,
      options: RuntimeConfigOptions(
        networkExtensionRoutingSettings: NetworkExtensionRoutingSettings(
          dnsCaptureEnabled: false,
          dnsFakeIPEnabled: false
        )
      )
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, false)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "redir-host")
  }

  func testRuntimeConfigAppliesUnifiedDelayAndExternalControllerCORS() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    external-controller-cors:
      allow-origins: ["https://old.example"]
      allow-private-network: false
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.unifiedDelay = true
    overrides.externalControllerCORS = ExternalControllerCORSSettings(
      enabled: true,
      allowPrivateNetwork: true,
      allowedOrigins: [
        "https://custom.example",
        "https://yacd.metacubex.one",
      ]
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let cors = try XCTUnwrap(yaml["external-controller-cors"] as? [String: Any])

    XCTAssertEqual(yaml["unified-delay"] as? Bool, true)
    XCTAssertEqual(cors["allow-private-network"] as? Bool, true)
    XCTAssertEqual(
      cors["allow-origins"] as? [String],
      [
        "tauri://localhost",
        "http://tauri.localhost",
        "http://localhost:3000",
        "https://custom.example",
        "https://yacd.metacubex.one",
      ]
    )
  }

  func testRuntimeConfigDefaultCORSOnlyIncludesFixedLocalOrigins() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    """
    let overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let cors = try XCTUnwrap(yaml["external-controller-cors"] as? [String: Any])

    XCTAssertEqual(cors["allow-origins"] as? [String], ExternalControllerCORSSettings.fixedLocalOrigins)
    XCTAssertEqual(cors["allow-private-network"] as? Bool, true)
  }

  func testRuntimeConfigRemovesExternalControllerCORSWhenDisabled() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    external-controller-cors:
      allow-origins: ["https://old.example"]
      allow-private-network: true
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.externalControllerCORS.enabled = false

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertNil(yaml["external-controller-cors"])
  }

  func testRuntimeConfigNormalizesLegacyExternalControllerHostAndPreservesPortSecret() throws {
    let source = """
    proxies:
      - name: DIRECT
        type: direct
    """
    for staleHost in ["localhost", "::1"] {
      var overrides = RuntimeOverrides.defaultForLaunch(secret: "ignored")
      overrides.externalControllerHost = staleHost
      overrides.externalControllerPort = 19197
      overrides.secret = "saved-secret"
      overrides.externalControllerCORS = ExternalControllerCORSSettings(
        enabled: false,
        allowPrivateNetwork: false,
        allowedOrigins: ["https://yacd.metacubex.one"]
      )

      let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
      let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

      XCTAssertEqual(overrides.externalControllerHost, "127.0.0.1")
      XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:19197")
      XCTAssertEqual(yaml["secret"] as? String, "saved-secret")
      XCTAssertNil(yaml["external-controller-cors"])
    }
  }

  func testRuntimeConfigMaterializerWritesUniqueRuntimeAndProviderFiles() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxRuntimeMaterializerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sourceURL = root.appendingPathComponent("source.txt")
    try """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#Provider%20Node
    """.write(to: sourceURL, atomically: true, encoding: .utf8)

    let runtimeURL = root.appendingPathComponent("profile.runtime.yaml")
    let providerURL = root.appendingPathComponent("profile.provider.txt")
    let materializer = RuntimeConfigMaterializer()
    var firstOverrides = RuntimeOverrides.defaultForLaunch(secret: "first-secret")
    firstOverrides.mixedPort = 7891
    var secondOverrides = RuntimeOverrides.defaultForLaunch(secret: "second-secret")
    secondOverrides.mixedPort = 7892

    let firstURL = try await materializer.materialize(
      RuntimeConfigMaterializationRequest(
        profileName: "Provider",
        sourcePath: sourceURL.path,
        runtimeConfigURL: runtimeURL,
        providerContentURL: providerURL,
        overrides: firstOverrides,
        selectionOverrides: [:]
      )
    )
    let secondURL = try await materializer.materialize(
      RuntimeConfigMaterializationRequest(
        profileName: "Provider",
        sourcePath: sourceURL.path,
        runtimeConfigURL: runtimeURL,
        providerContentURL: providerURL,
        overrides: secondOverrides,
        selectionOverrides: [:]
      )
    )

    XCTAssertNotEqual(firstURL, secondURL)
    XCTAssertNotEqual(firstURL, runtimeURL)
    XCTAssertNotEqual(secondURL, runtimeURL)

    let firstYAML = try XCTUnwrap(Yams.load(yaml: String(contentsOf: firstURL, encoding: .utf8)) as? [String: Any])
    let secondYAML = try XCTUnwrap(Yams.load(yaml: String(contentsOf: secondURL, encoding: .utf8)) as? [String: Any])
    XCTAssertEqual(firstYAML["secret"] as? String, "first-secret")
    XCTAssertEqual(secondYAML["secret"] as? String, "second-secret")

    let firstProviders = try XCTUnwrap(firstYAML["proxy-providers"] as? [String: Any])
    let firstProvider = try XCTUnwrap(firstProviders["clashmax-subscription-provider"] as? [String: Any])
    let firstProviderPath = try XCTUnwrap(firstProvider["path"] as? String)
    XCTAssertNotEqual(firstProviderPath, providerURL.path)
    XCTAssertTrue(FileManager.default.fileExists(atPath: firstProviderPath))
    XCTAssertEqual(try posixPermissions(at: firstURL), SecureFileIO.privateFilePermissions)
    XCTAssertEqual(try posixPermissions(at: URL(fileURLWithPath: firstProviderPath)), SecureFileIO.privateFilePermissions)
  }

  func testRuntimeConfigMaterializerCarriesTheNormalizationNotes() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxRuntimeNotesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceURL = root.appendingPathComponent("source.yaml")
    try "port: 7890\nsocks-port: 7891\n\(Self.minimalProfileSource)\n".write(to: sourceURL, atomically: true, encoding: .utf8)

    let result = try await RuntimeConfigMaterializer().materializeResult(
      RuntimeConfigMaterializationRequest(
        profileName: "Ports",
        sourcePath: sourceURL.path,
        runtimeConfigURL: root.appendingPathComponent("profile.runtime.yaml"),
        providerContentURL: root.appendingPathComponent("profile.provider.txt"),
        overrides: RuntimeOverrides.defaultForLaunch(secret: "notes-secret"),
        selectionOverrides: [:]
      )
    )

    XCTAssertEqual(
      result.normalizationNotes,
      ["Ignored the profile's own inbound listener ports (port: 7890, socks-port: 7891); ClashMax only exposes mixed-port."]
    )
    let runtimeYAML = try XCTUnwrap(Yams.load(yaml: String(contentsOf: result.runtimeConfigURL, encoding: .utf8)) as? [String: Any])
    XCTAssertNil(runtimeYAML["port"])
    XCTAssertEqual(runtimeYAML["mixed-port"] as? Int, 7890)
  }

  func testProfileListenerOnAnAppPortIsRefusedBeforeLaunch() throws {
    // Measured against the bundled core: a typed `listeners:` inbound on the mixed port takes it
    // before the mixed listener the same way a root `port:` did. It is not edited; it is refused.
    let source = """
    listeners:
      - name: profile-http
        type: http
        port: 7890
        listen: 127.0.0.1
    \(Self.minimalProfileSource)
    """

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(from: source, overrides: .defaultForLaunch(secret: "secret-token"))
    ) { error in
      let message = String(describing: error)
      XCTAssertTrue(message.contains("Profile listener \"profile-http\" uses port 7890, which is ClashMax's mixed-port"), message)
    }

    // A listener on any other port is passed through untouched.
    let harmless = source.replacingOccurrences(of: "port: 7890", with: "port: 7899")
    let output = try ConfigNormalizer().runtimeConfig(from: harmless, overrides: .defaultForLaunch(secret: "secret-token"))
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let listeners = try XCTUnwrap(yaml["listeners"] as? [[String: Any]])
    XCTAssertEqual(listeners.first?["port"] as? Int, 7899)

    // The controller port is ClashMax's too.
    let controller = source.replacingOccurrences(of: "port: 7890", with: "port: 9097")
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(from: controller, overrides: .defaultForLaunch(secret: "secret-token"))
    ) { error in
      XCTAssertTrue(String(describing: error).contains("ClashMax's controller port"), String(describing: error))
    }
  }

  func testRuntimeConfigMaterializerSideLoadsProviderContentForPreflight() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxRuntimeSideLoadTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sourceURL = root.appendingPathComponent("source.txt")
    let originalProviderContent = """
    trojan://original-password@remote.example:443?sni=remote.example#Remote%20Node
    """
    try originalProviderContent.write(to: sourceURL, atomically: true, encoding: .utf8)
    let sideLoadedProviderURL = root.appendingPathComponent("local-provider.txt")
    let sideLoadedProviderContent = """
    vless://00000000-0000-0000-0000-000000000000@local.example:443?security=tls&sni=local.example#Local%20Node
    """
    try sideLoadedProviderContent.write(to: sideLoadedProviderURL, atomically: true, encoding: .utf8)

    let runtimeURL = root.appendingPathComponent("profile.runtime.yaml")
    let providerURL = root.appendingPathComponent("profile.provider.txt")
    let result = try await RuntimeConfigMaterializer().materializeResult(
      RuntimeConfigMaterializationRequest(
        profileName: "Provider",
        sourcePath: sourceURL.path,
        runtimeConfigURL: runtimeURL,
        providerContentURL: providerURL,
        overrides: RuntimeOverrides.defaultForLaunch(secret: "side-load-secret"),
        selectionOverrides: ["Proxy": "Local Node"],
        sideLoadedProviderContentPath: sideLoadedProviderURL.path
      )
    )

    let runtimeYAML = try XCTUnwrap(Yams.load(yaml: String(contentsOf: result.runtimeConfigURL, encoding: .utf8)) as? [String: Any])
    let providers = try XCTUnwrap(runtimeYAML["proxy-providers"] as? [String: Any])
    let provider = try XCTUnwrap(providers["clashmax-subscription-provider"] as? [String: Any])
    let providerPath = try XCTUnwrap(provider["path"] as? String)
    let groups = try XCTUnwrap(runtimeYAML["proxy-groups"] as? [[String: Any]])
    let proxyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Proxy" }))
    XCTAssertEqual(providerPath, result.providerContentURL?.path)
    XCTAssertEqual(proxyGroup["default-selected"] as? String, "Local Node")
    XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: providerPath), encoding: .utf8), sideLoadedProviderContent)
    XCTAssertEqual(try String(contentsOf: sourceURL, encoding: .utf8), originalProviderContent)
    XCTAssertEqual(try posixPermissions(at: result.runtimeConfigURL), SecureFileIO.privateFilePermissions)
    XCTAssertEqual(try posixPermissions(at: URL(fileURLWithPath: providerPath)), SecureFileIO.privateFilePermissions)
  }

  func testRuntimeConfigMaterializerRejectsProviderSideLoadForNormalClashConfig() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxRuntimeSideLoadRejectTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sourceURL = root.appendingPathComponent("profile.yaml")
    try """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct]
    rules:
      - MATCH,Proxy
    """.write(to: sourceURL, atomically: true, encoding: .utf8)
    let sideLoadedProviderURL = root.appendingPathComponent("local-provider.txt")
    try "trojan://password@example.com:443#Local\n".write(to: sideLoadedProviderURL, atomically: true, encoding: .utf8)

    await XCTAssertThrowsErrorAsync {
      _ = try await RuntimeConfigMaterializer().materializeResult(
        RuntimeConfigMaterializationRequest(
          profileName: "Normal",
          sourcePath: sourceURL.path,
          runtimeConfigURL: root.appendingPathComponent("runtime.yaml"),
          providerContentURL: root.appendingPathComponent("provider.txt"),
          overrides: RuntimeOverrides.defaultForLaunch(secret: "side-load-secret"),
          selectionOverrides: [:],
          sideLoadedProviderContentPath: sideLoadedProviderURL.path
        )
      )
    } handler: { error in
      guard case let ConfigNormalizer.NormalizerError.invalidProfile(message) = error else {
        return XCTFail("Expected provider side-load rejection, got \(error).")
      }
      XCTAssertEqual(
        message,
        String(localized: "Provider side-load preflight is only available for app-managed provider subscriptions.")
      )
    }
  }

  func testRuntimeConfigMaterializerRetainsProtectedActiveAndNewestGenerations() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxRuntimeRetentionTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let sourceURL = root.appendingPathComponent("source.txt")
    try """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#Provider%20Node
    """.write(to: sourceURL, atomically: true, encoding: .utf8)

    let runtimeURL = root.appendingPathComponent("profile.runtime.yaml")
    let providerURL = root.appendingPathComponent("profile.provider.txt")
    let unmanagedURLs = [
      runtimeURL,
      providerURL,
      root.appendingPathComponent("profile.runtime.not-a-uuid.yaml"),
      root.appendingPathComponent("profile.provider.not-a-uuid.txt"),
      root.appendingPathComponent(".profile.runtime.\(UUID().uuidString).yaml.tmp"),
      root.appendingPathComponent("other-profile.runtime.\(UUID().uuidString).yaml"),
    ]
    for url in unmanagedURLs {
      try "unmanaged".write(to: url, atomically: true, encoding: .utf8)
    }

    let materializer = RuntimeConfigMaterializer()
    var results: [RuntimeConfigMaterializationResult] = []
    for index in 0..<5 {
      var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-\(index)")
      overrides.mixedPort = 7890 + index
      let protectedURLs = results.first?.artifactURLs ?? []
      let result = try await materializer.materializeResult(
        RuntimeConfigMaterializationRequest(
          profileName: "Provider",
          sourcePath: sourceURL.path,
          runtimeConfigURL: runtimeURL,
          providerContentURL: providerURL,
          overrides: overrides,
          selectionOverrides: [:],
          protectedArtifactURLs: protectedURLs,
          retainedGenerationCount: 2
        )
      )
      try setModificationDate(Date(timeIntervalSince1970: TimeInterval(index + 1)), for: result.artifactURLs)
      results.append(result)
    }

    let retainedResults = [results[0], results[3], results[4]]
    for result in retainedResults {
      XCTAssertTrue(FileManager.default.fileExists(atPath: result.runtimeConfigURL.path))
      let providerContentURL = try XCTUnwrap(result.providerContentURL)
      XCTAssertTrue(FileManager.default.fileExists(atPath: providerContentURL.path))
      XCTAssertEqual(try posixPermissions(at: result.runtimeConfigURL), SecureFileIO.privateFilePermissions)
      XCTAssertEqual(try posixPermissions(at: providerContentURL), SecureFileIO.privateFilePermissions)
      XCTAssertEqual(try providerContentPath(in: result.runtimeConfigURL), providerContentURL.path)
    }

    for result in [results[1], results[2]] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: result.runtimeConfigURL.path))
      if let providerContentURL = result.providerContentURL {
        XCTAssertFalse(FileManager.default.fileExists(atPath: providerContentURL.path))
      }
    }
    for url in unmanagedURLs {
      XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) should not be removed")
    }
  }

  func testEffectiveRuntimeConfigSnapshotRedactsSecretsAndExplainsLayers() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ClashMaxEffectiveConfigTests-\(UUID().uuidString)", isDirectory: true)
    let paths = RuntimePaths(
      appSupport: root,
      profiles: root.appendingPathComponent("Profiles", isDirectory: true),
      runtime: root.appendingPathComponent("Runtime", isDirectory: true),
      subscriptions: root.appendingPathComponent("Subscriptions", isDirectory: true),
      logs: root.appendingPathComponent("Logs", isDirectory: true)
    )
    try paths.prepareDirectories()
    let sourceURL = paths.profiles.appendingPathComponent("provider.txt")
    try """
    trojan://provider-password@example.com:443?sni=example.com#Secret%20Node
    """.write(to: sourceURL, atomically: true, encoding: .utf8)
    let profile = Profile(
      id: UUID(),
      name: "Provider Profile",
      source: .localFile(originalPath: nil),
      originalConfigPath: sourceURL.path,
      subscriptionProviderOptions: SubscriptionProviderOptions(
        runtimeMergeYAML: """
        proxies:
          - name: Secret Merge
            type: vmess
            uuid: 00000000-0000-0000-0000-000000000000
        proxy-providers:
          Remote:
            type: http
            url: https://token@example.com/profile.yaml
        """,
        ruleOverlay: RuleOverlaySettings(
          enabled: true,
          appendRules: [
            ManagedRuleOverlayRule(kind: .domainSuffix, value: "profile.example", policy: "DIRECT"),
          ]
        )
      )
    )
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "controller-secret")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "global.example", policy: "DIRECT"),
      ]
    )
    let snippet = RuntimeSnippet(
      name: "Snippet Secret",
      enabled: true,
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

    let snapshot = try await EffectiveRuntimeConfigBuilder().snapshot(
      profile: profile,
      paths: paths,
      overrides: overrides,
      selectionOverrides: [:],
      runtimeSnippets: [snippet],
      preflight: .disabled
    )

    XCTAssertEqual(snapshot.layers.map(\.title), [
      "Original profile",
      "Provider materialization",
      "Global overlay",
      "Profile overlay",
      "Snippets",
      "Manual Proxy",
      "Upstream Proxy",
      "DNS override",
      "Sniffer",
      "Raw YAML overrides",
      "Final runtime YAML",
    ])
    XCTAssertEqual(snapshot.preflightStatus, .notRun)
    // The sniffer gets a labeled layer of its own, the way dns-override already does (roadmap A1b).
    let snifferLayer = try XCTUnwrap(snapshot.layers.first { $0.id == "sniffer" })
    XCTAssertTrue(snifferLayer.isActive)
    XCTAssertEqual(snapshot.sniffer.source, .appManaged)
    XCTAssertTrue(snifferLayer.redactedContent.contains("sniff.TLS"))
    let exported = snapshot.redactedReportText
    XCTAssertTrue(exported.contains("DOMAIN-SUFFIX,global.example,DIRECT"))
    XCTAssertTrue(exported.contains("DOMAIN-SUFFIX,profile.example,DIRECT"))
    XCTAssertTrue(exported.contains("DOMAIN-SUFFIX,snippet.example,DIRECT"))
    XCTAssertTrue(exported.contains("<redacted>"))
    XCTAssertFalse(exported.contains("controller-secret"))
    XCTAssertFalse(exported.contains("provider-password"))
    XCTAssertFalse(exported.contains("00000000-0000-0000-0000-000000000000"))
    XCTAssertFalse(exported.contains("token@example.com"))
    XCTAssertFalse(exported.contains(paths.runtime.path))
  }

  /// The URI pass runs over each scalar and again over the dumped YAML; the second pass used to
  /// re-match its own output and render every http(s) URL as `https://<redacted>>`.
  func testDisplayRedactorRedactsAURLOnceAndIsIdempotent() {
    let yaml = """
    geox-url:
      geoip: https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat
    proxies:
      - name: Share
        type: ss
        server: s.example.com
        port: 443
        plugin-opts:
          host: ss://YWVzOnBhc3M@s.example.com:443
    """

    let once = RuntimeConfigDisplayRedactor.redacted(yaml, controllerSecret: "")
    let twice = RuntimeConfigDisplayRedactor.redacted(once, controllerSecret: "")

    XCTAssertTrue(once.contains("geoip: https://<redacted>\n"), once)
    XCTAssertTrue(once.contains("host: ss://<redacted>\n"), once)
    XCTAssertFalse(once.contains("<redacted>>"), once)
    XCTAssertEqual(once, twice)
  }

  /// Every credential key mihomo v1.19.31 documents must stay out of the Effective Config view and
  /// exported reports, while the look-alike keys that are public or merely name a placement stay
  /// readable, since they are what a user is debugging.
  func testRuntimeConfigDisplayRedactorHidesMihomoCredentialKeys() {
    let yaml = """
    authentication:
      - "lan-user:lan-auth-pass"
    proxies:
      - name: overlay
        type: easytier
        network-name: team
        network-secret: et-network-secret
        local-private-key: et-private-key-material
        local-public-key: et-public-key-material
      - name: wg
        type: wireguard
        public-key: wg-public-key-material
        pre-shared-key: wg-psk-material
        amnezia-wg-option:
          header-protection-key: awg-hpk-material
          rekey-after-time: 120
      - name: tail
        type: tailscale
        auth-key: tskey-auth-material
      - name: vpn
        type: openvpn
        key: ovpn-client-key-material
        tls-auth: ovpn-tls-auth-material
        tls-crypt: ovpn-tls-crypt-material
        tls-crypt-v2: ovpn-tls-crypt-v2-material
        key-direction: "1"
      - name: kcp
        type: ss
        plugin-opts:
          seed: kcp-seed-material
      - name: mirror
        type: vless
        ech-key: ech-key-material
        tlsmirror-opts:
          primary-key: mirror-primary-key-material
        xhttp-opts:
          x-padding-key: x_padding
          session-key: session-slot-name
          seq-key: seq-slot-name
          uplink-data-key: uplink-slot-name
      - name: zt
        type: zerotier
        orbit:
          - world: "0123456789abcdef"
            seed: "9876543210"
    """

    let redacted = RuntimeConfigDisplayRedactor.redacted(yaml, controllerSecret: "controller-secret")

    for secret in [
      "lan-auth-pass",
      "et-network-secret",
      "et-private-key-material",
      "wg-psk-material",
      "awg-hpk-material",
      "tskey-auth-material",
      "ovpn-client-key-material",
      "ovpn-tls-auth-material",
      "ovpn-tls-crypt-material",
      "ovpn-tls-crypt-v2-material",
      "kcp-seed-material",
      "ech-key-material",
      "mirror-primary-key-material",
    ] {
      XCTAssertFalse(redacted.contains(secret), secret)
    }
    for visible in [
      "et-public-key-material",
      "wg-public-key-material",
      "x_padding",
      "session-slot-name",
      "seq-slot-name",
      "uplink-slot-name",
      // A moon root's node ID is public, unlike an mKCP `seed`.
      "9876543210",
    ] {
      XCTAssertTrue(redacted.contains(visible), visible)
    }
  }

  func testEffectiveRuntimeConfigDiffCapsLargeSingleLineChangeWithoutFullReplacement() throws {
    let oldLines = (0..<701).map { "rule-\($0)" }
    var newLines = oldLines
    newLines[350] = "rule-350-updated"

    let rows = EffectiveRuntimeConfigLineDiff.diff(
      oldText: oldLines.joined(separator: "\n"),
      newText: newLines.joined(separator: "\n")
    )

    XCTAssertTrue(rows.contains { $0.kind == .removed && $0.text == "rule-350" })
    XCTAssertTrue(rows.contains { $0.kind == .added && $0.text == "rule-350-updated" })
    XCTAssertLessThan(rows.filter { $0.kind == .removed }.count, oldLines.count)
    XCTAssertLessThan(rows.filter { $0.kind == .added }.count, newLines.count)
  }

  func testEffectiveRuntimeConfigDiffCapsCompletelyDifferentLargeFiles() throws {
    let oldLines = (0..<701).map { "old-rule-\($0)" }
    let newLines = (0..<701).map { "new-rule-\($0)" }

    let rows = EffectiveRuntimeConfigLineDiff.diff(
      oldText: oldLines.joined(separator: "\n"),
      newText: newLines.joined(separator: "\n")
    )

    XCTAssertLessThanOrEqual(rows.count, 1_200)
    XCTAssertTrue(rows.contains { $0.kind == .omitted })
    XCTAssertEqual(rows.first?.kind, .removed)
    XCTAssertEqual(rows.last?.kind, .added)
  }

  func testURIProviderContentBuildsRuntimeConfigWithFileProvider() throws {
    let source = """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#VLESS%20Node
    hysteria2://password@example.net:8443?sni=example.net&insecure=1#Hysteria2%20Node
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/Users/test/Library/Application Support/ClashMax/Runtime/provider.txt",
      profileName: "Xboard",
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let provider = try XCTUnwrap(providers["clashmax-subscription-provider"] as? [String: Any])

    XCTAssertEqual(provider["type"] as? String, "file")
    XCTAssertEqual(provider["path"] as? String, "/Users/test/Library/Application Support/ClashMax/Runtime/provider.txt")
    XCTAssertNotNil(provider["health-check"])
    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
    XCTAssertEqual(yaml["secret"] as? String, "secret-token")

    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let proxyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Proxy" }))
    XCTAssertEqual(proxyGroup["type"] as? String, "select")
    XCTAssertEqual(proxyGroup["use"] as? [String], ["clashmax-subscription-provider"])
    XCTAssertEqual(proxyGroup["proxies"] as? [String], ["Auto", "DIRECT"])
    XCTAssertEqual(yaml["rules"] as? [String], ["MATCH,Proxy"])
  }

  func testSubscriptionProviderOptionsDecodeMissingTemplateVersionAsLegacyV1() throws {
    let decoded = try JSONDecoder().decode(SubscriptionProviderOptions.self, from: Data("""
    {
      "intervalSeconds": 300,
      "generatedTemplate": "minimal"
    }
    """.utf8))

    XCTAssertEqual(decoded.generatedTemplateVersion, 1)
    XCTAssertEqual(SubscriptionProviderOptions.default.generatedTemplateVersion, 2)
    XCTAssertTrue(SubscriptionTemplateKind.minimal.versionSummary(version: 2).contains("v2"))
  }

  func testProviderBackedLegacyV1DoesNotEmitDNS() throws {
    let source = "trojan://password@example.com:443#Trojan\n"
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(generatedTemplateVersion: 1)

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertNil(yaml["dns"])
  }

  func testProviderBackedV2EmitsDNSBase() throws {
    let source = "trojan://password@example.com:443#Trojan\n"

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let fallbackFilter = try XCTUnwrap(dns["fallback-filter"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["ipv6"] as? Bool, false)
    XCTAssertEqual(dns["respect-rules"] as? Bool, true)
    XCTAssertEqual(dns["use-system-hosts"] as? Bool, true)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "fake-ip")
    XCTAssertEqual(dns["fake-ip-range"] as? String, "198.18.0.1/16")
    XCTAssertEqual(dns["default-nameserver"] as? [String], ["223.5.5.5", "119.29.29.29"])
    // respect-rules above makes this mandatory; without it Mihomo refuses to start at all.
    XCTAssertEqual(dns["proxy-server-nameserver"] as? [String], ["223.5.5.5", "119.29.29.29"])
    XCTAssertEqual(dns["nameserver"] as? [String], ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"])
    XCTAssertEqual(dns["fallback"] as? [String], ["tls://8.8.4.4", "tls://1.1.1.1"])
    XCTAssertEqual(fallbackFilter["geoip"] as? Bool, true)
    XCTAssertEqual(fallbackFilter["geoip-code"] as? String, "CN")
  }

  func testProviderBackedV2DNSCanBeOverriddenByRuntimeSettings() throws {
    let source = "trojan://password@example.com:443#Trojan\n"
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.dnsEnabled = false
    overrides.ipv6Enabled = true

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: overrides
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, false)
    XCTAssertEqual(dns["ipv6"] as? Bool, true)
  }

  // MARK: - Issue #33: the profile's own inbound ports must not collide with mixed-port

  func testProfileInboundPortsAreDroppedSoOnlyMixedPortRemains() throws {
    // czw63's subscription shipped `port: 7890` + `socks-port: 7891`. Mihomo opens HTTP before
    // Mixed, so the plain HTTP listener took 7890 and the mixed listener never started.
    let source = """
    port: 7890
    socks-port: 7891
    redir-port: 7892
    tproxy-port: 7893
    \(Self.minimalProfileSource)
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.mixedPort = 7890

    let generation = try ConfigNormalizer().generateRuntimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    for key in ConfigNormalizer.profileInboundPortKeys {
      XCTAssertNil(yaml[key], "\(key) must not survive normalization")
    }
    XCTAssertFalse(generation.yaml.contains("socks-port"), generation.yaml)
    XCTAssertEqual(generation.notes.count, 1)
    let note = try XCTUnwrap(generation.notes.first)
    XCTAssertTrue(note.contains("port: 7890"), note)
    XCTAssertTrue(note.contains("socks-port: 7891"), note)
    XCTAssertTrue(note.contains("redir-port: 7892"), note)
    XCTAssertTrue(note.contains("tproxy-port: 7893"), note)
    XCTAssertTrue(note.contains("mixed-port"), note)

    // The String-returning entry point is the same generation.
    XCTAssertEqual(
      try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides),
      generation.yaml
    )
  }

  func testProfileWithoutInboundPortsProducesNoNormalizationNote() throws {
    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token")
    )

    XCTAssertEqual(generation.notes, [])
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])
    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
  }

  func testRuntimeMergeYAMLCannotReintroduceProfileInboundPorts() throws {
    // The legacy per-profile merge runs before the app-managed keys are written, so it is the
    // other way a subscription's `port:` used to reach the core.
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      port: 7890
      socks-port: 7891
      """
    )

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertNil(yaml["port"])
    XCTAssertNil(yaml["socks-port"])
    XCTAssertEqual(generation.notes.count, 1)
    XCTAssertTrue(generation.notes[0].contains("port: 7890"), generation.notes[0])
  }

  func testProviderBackedProfileWithInboundPortOverrideStillOnlyExposesMixedPort() throws {
    // URI subscriptions go through the generated provider template rather than the profile
    // mapping; a merge that injects `port:` into that template must be stripped the same way.
    let source = "trojan://password@example.com:443#Trojan\n"
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      port: 7890
      redir-port: 7892
      """
    )

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    for key in ConfigNormalizer.profileInboundPortKeys {
      XCTAssertNil(yaml[key], key)
    }
    XCTAssertNotNil(yaml["proxy-providers"], "the provider template itself must survive")
    XCTAssertEqual(generation.notes.count, 1)
  }

  func testRawYAMLSnippetCannotReintroduceProfileInboundPorts() throws {
    // `mixed-port` is reserved in a raw patch; `port:` is not, but it is applied after every
    // app-managed write and would recreate the collision, so it is dropped with a note too.
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "Inbound", payload: .rawYAML(RawYAMLPatchSettings(yaml: "port: 7890\nsocks-port: 7891\n"))),
    ]

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertNil(yaml["port"])
    XCTAssertNil(yaml["socks-port"])
    XCTAssertEqual(
      generation.notes,
      ["Ignored the raw YAML snippet's own inbound listener ports (port: 7890, socks-port: 7891); ClashMax only exposes mixed-port."]
    )
  }

  func testProfileControllerVariantsAreDroppedSoOnlyTheAppControllerRemains() throws {
    // The unix socket answers without the secret (measured on v1.19.31), so a profile that ships
    // one hands the core to every process on this Mac. Default options: a local file is covered
    // too, not only a subscription.
    let source = """
    external-controller: 0.0.0.0:9090
    secret: author-known-secret
    external-controller-tls: 0.0.0.0:9443
    external-controller-unix: /tmp/mihomo.sock
    external-controller-pipe: \\\\.\\pipe\\mihomo
    \(Self.minimalProfileSource)
    """

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
    XCTAssertEqual(yaml["secret"] as? String, "secret-token")
    for key in ConfigNormalizer.profileControllerVariantKeys {
      XCTAssertNil(yaml[key], "\(key) must not survive normalization")
    }
    XCTAssertFalse(generation.yaml.contains("mihomo.sock"), generation.yaml)
    XCTAssertEqual(
      generation.notes,
      [
        "Ignored the profile's own extra control API listeners (external-controller-tls: 0.0.0.0:9443, external-controller-unix: /tmp/mihomo.sock, external-controller-pipe: \\\\.\\pipe\\mihomo); ClashMax serves the control API only on external-controller, behind its own secret.",
      ]
    )
  }

  func testProfileWithOnlyTheAppControllerKeysProducesNoControllerNote() throws {
    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: "external-controller: 0.0.0.0:9090\nsecret: s\n\(Self.minimalProfileSource)",
      overrides: .defaultForLaunch(secret: "secret-token")
    )

    XCTAssertEqual(generation.notes, [], "the managed controller is overwritten, not reported as dropped")
  }

  func testRawYAMLSnippetsRefuseEveryControllerVariantTheNormalizerDrops() {
    // The normalizer only filters the profile layer; a raw snippet is held off by the policy. The
    // two lists must not drift apart, or a snippet could reopen what a profile no longer can.
    XCTAssertTrue(
      Set(ConfigNormalizer.profileControllerVariantKeys).isSubset(of: RawYAMLPatchPolicy.reservedControlChannelKeys)
    )
    for key in ConfigNormalizer.profileControllerVariantKeys {
      XCTAssertThrowsError(try RawYAMLPatchPolicy.validateReservedKeys(in: [key: "x"]), key)
    }
  }

  // MARK: - C1: a profile's `authentication:` must not lock this Mac out of mixed-port

  func testInboundAuthenticationExemptsOnlyLoopbackSoTheMixedPortStaysUsable() throws {
    // Measured on v1.19.31: without the exemption the mixed port answered apps on this Mac 407 and
    // the SOCKS5 readiness probe 05 02. The list itself stays, because it is what gates the
    // exposed listener below — the bundled-core test checks that against the real core.
    let source = """
    authentication:
      - "lan-user:lan-pass"
    listeners:
      - {name: lan, type: mixed, listen: 0.0.0.0, port: 7999}
    \(Self.minimalProfileSource)
    """

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["authentication"] as? [String], ["lan-user:lan-pass"])
    XCTAssertEqual(yaml["skip-auth-prefixes"] as? [String], ["127.0.0.0/8", "::1/128"])
    let facts = ListenerRuntimeFacts.facts(from: yaml)
    XCTAssertTrue(facts.hasInboundAuthentication)
    XCTAssertEqual(facts.exposedListeners.map(\.name), ["lan"])
    XCTAssertEqual(
      generation.notes,
      ["Let apps on this Mac use mixed-port without the config's inbound authentication (added 127.0.0.0/8, ::1/128 to skip-auth-prefixes); other machines still need its credentials."]
    )
  }

  func testProfileSkipAuthPrefixesAreKeptAndOnlyMissingLoopbackIsAdded() throws {
    func generate(_ prefixes: String) throws -> (prefixes: [String]?, notes: [String]) {
      let source = """
      authentication: ["lan-user:lan-pass"]
      skip-auth-prefixes: \(prefixes)
      \(Self.minimalProfileSource)
      """
      let generation = try ConfigNormalizer().generateRuntimeConfig(
        from: source,
        overrides: .defaultForLaunch(secret: "secret-token")
      )
      let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])
      return (yaml["skip-auth-prefixes"] as? [String], generation.notes)
    }

    let partial = try generate(#"["192.168.8.0/24", "::1/128"]"#)
    XCTAssertEqual(partial.prefixes, ["192.168.8.0/24", "::1/128", "127.0.0.0/8"])
    XCTAssertEqual(partial.notes.count, 1)
    XCTAssertTrue(partial.notes[0].contains("(added 127.0.0.0/8 to skip-auth-prefixes)"), partial.notes[0])
    // The profile's own LAN range stays, and the note does not claim every other machine still
    // needs the credentials (measured: such a range let a LAN source in without them).
    XCTAssertTrue(
      partial.notes[0].hasSuffix("other machines still need its credentials, except sources in 192.168.8.0/24, which the config's own skip-auth-prefixes exempts."),
      partial.notes[0]
    )

    // A single prefix written as a scalar becomes a list instead of being dropped.
    XCTAssertEqual(try generate("10.0.0.0/8").prefixes, ["10.0.0.0/8", "127.0.0.0/8", "::1/128"])

    let complete = try generate(#"["127.0.0.0/8", "::1/128"]"#)
    XCTAssertEqual(complete.prefixes, ["127.0.0.0/8", "::1/128"])
    XCTAssertEqual(complete.notes, [])
  }

  func testWithoutInboundAuthenticationSkipAuthPrefixesAreLeftAsAuthored() throws {
    for source in [
      Self.minimalProfileSource,
      "authentication: []\n\(Self.minimalProfileSource)",
      "skip-auth-prefixes: [10.0.0.0/8]\n\(Self.minimalProfileSource)",
    ] {
      let generation = try ConfigNormalizer().generateRuntimeConfig(
        from: source,
        overrides: .defaultForLaunch(secret: "secret-token")
      )
      let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])
      let authored = try XCTUnwrap(Yams.load(yaml: source) as? [String: Any])["skip-auth-prefixes"] as? [String]
      XCTAssertEqual(yaml["skip-auth-prefixes"] as? [String], authored, source)
      XCTAssertEqual(generation.notes, [], source)
    }
  }

  func testRawYAMLSnippetAuthenticationStillLeavesLoopbackExempt() throws {
    // The user's own snippet may add the list to share the proxy on the LAN and replace the
    // prefixes in the same breath; the exemption holds after the last write, like the port promise.
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "LAN sharing",
        payload: .rawYAML(RawYAMLPatchSettings(
          yaml: "authentication:\n  - \"phone:phone-pass\"\nskip-auth-prefixes:\n  - 10.0.0.0/8\n",
          listStrategy: .replace
        ))
      ),
    ]

    let generation = try ConfigNormalizer().generateRuntimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: generation.yaml) as? [String: Any])

    XCTAssertEqual(yaml["authentication"] as? [String], ["phone:phone-pass"])
    XCTAssertEqual(yaml["skip-auth-prefixes"] as? [String], ["10.0.0.0/8", "127.0.0.0/8", "::1/128"])
    XCTAssertEqual(generation.notes.count, 1)
  }

  func testProviderOptionsGuardrailMarksDangerousYAMLKeys() throws {
    let options = SubscriptionProviderOptions(
      overrideYAML: """
      dns:
        enable: true
      """,
      runtimeMergeYAML: """
      external-controller: 0.0.0.0:9090
      secret: leaked
      mixed-port: 7899
      tun:
        enable: true
      listeners: []
      """
    )

    let report = SubscriptionProviderOptionsGuardrailReport.analyze(options: options)
    let keyPaths = Set(report.risks.map(\.keyPath))

    XCTAssertTrue(keyPaths.contains("dns"))
    XCTAssertTrue(keyPaths.contains("external-controller"))
    XCTAssertTrue(keyPaths.contains("secret"))
    XCTAssertTrue(keyPaths.contains("mixed-port"))
    XCTAssertTrue(keyPaths.contains("tun"))
    XCTAssertTrue(keyPaths.contains("listeners"))
    XCTAssertTrue(report.hasDangerousRisks)
    XCTAssertTrue(report.runtimeDiff.contains { $0.isAdvanced && $0.before != $0.after })
  }

  func testProviderOptionsGuardrailFlagsSnifferOverridesWithTheDomainRuleConsequence() throws {
    let options = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      sniffer:
        enable: false
      """
    )

    let report = SubscriptionProviderOptionsGuardrailReport.analyze(options: options)
    let sniffer = try XCTUnwrap(report.risks.first { $0.keyPath == "sniffer" })

    // A subscription that turns sniffing off exposes nothing, so this is not "danger" the way a
    // leaked secret is. It is still a warning because every DOMAIN rule silently stops matching
    // IP-dialed traffic, and the message has to name that instead of only saying "app-managed".
    XCTAssertEqual(sniffer.severity, .warning)
    XCTAssertTrue(sniffer.message.contains("DOMAIN"), sniffer.message)
    XCTAssertFalse(report.hasDangerousRisks)
  }

  func testURIProviderContentAcceptsMihomo11925SchemesAndUnknownURIs() throws {
    XCTAssertEqual(
      try ProfileConfigInspector.format(of: "tailscale://tag@example.com:443#Tail\n"),
      .proxyProviderContent
    )
    XCTAssertEqual(
      try ProfileConfigInspector.format(of: "openvpn://profile@example.com:1194#OVPN\n"),
      .proxyProviderContent
    )
    XCTAssertEqual(
      try ProfileConfigInspector.format(of: "futureproxy://token@example.com:443#Future\n"),
      .proxyProviderContent
    )
  }

  func testURIProviderContentWritesAppManagedProviderOptions() throws {
    let source = "trojan://password@example.com:443?sni=example.com#Trojan%20Node\n"
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      intervalSeconds: 600,
      filter: "HK|JP",
      excludeFilter: "expired",
      excludeType: "direct",
      overrideYAML: """
      additional-prefix: "[CM] "
      udp: true
      """,
      requestHeaders: [SubscriptionRequestHeader(name: "Authorization", value: "Bearer secret")],
      fetchProxy: .localClashProxy
    )

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let provider = try XCTUnwrap(providers["clashmax-subscription-provider"] as? [String: Any])
    let override = try XCTUnwrap(provider["override"] as? [String: Any])

    XCTAssertEqual(provider["interval"] as? Int, 600)
    XCTAssertEqual(provider["filter"] as? String, "HK|JP")
    XCTAssertEqual(provider["exclude-filter"] as? String, "expired")
    XCTAssertEqual(provider["exclude-type"] as? String, "direct")
    XCTAssertEqual(override["additional-prefix"] as? String, "[CM] ")
    XCTAssertEqual(override["udp"] as? Bool, true)
    XCTAssertNil(provider["header"])
    XCTAssertNil(provider["proxy"])
  }

  func testURIProviderContentCanCustomizeGeneratedGroupsAndFinalPolicy() throws {
    let source = "trojan://password@example.com:443?sni=example.com#Trojan%20Node\n"
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      primaryGroupName: "Manual",
      autoGroupName: "Latency",
      finalRulePolicy: "Manual"
    )

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let manualGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Manual" }))
    let latencyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Latency" }))

    XCTAssertEqual(manualGroup["type"] as? String, "select")
    XCTAssertEqual(manualGroup["proxies"] as? [String], ["Latency", "DIRECT"])
    XCTAssertEqual(latencyGroup["type"] as? String, "url-test")
    XCTAssertEqual(yaml["rules"] as? [String], ["MATCH,Manual"])
  }

  func testProfileConfigInspectorRequiresProxySequencesToContainMappings() throws {
    XCTAssertThrowsError(try ProfileConfigInspector.format(of: "proxies: [DIRECT]\n")) { error in
      guard let formatError = error as? ProfileConfigFormatError,
            case .missingProxyDefinitions = formatError
      else {
        return XCTFail("Expected missing proxy definitions, got \(error).")
      }
    }
    XCTAssertEqual(
      try ProfileConfigInspector.format(of: "proxies:\n  - name: DIRECT\n    type: direct\n"),
      .clashConfig
    )
  }

  func testProviderContentClassifierDistinguishesRuntimeKinds() throws {
    let shareLinks = "trojan://password@example.com:443#Trojan\nvless://uuid@example.net:443#VLESS\n"
    let encodedLinks = Data(shareLinks.utf8).base64EncodedString()

    XCTAssertEqual(
      try ProfileConfigInspector.contentKind(of: """
      proxies:
        - name: DIRECT
          type: direct
      proxy-groups:
        - name: Proxy
          type: select
          proxies: [DIRECT]
      rules:
        - MATCH,DIRECT
      """),
      .clashConfig
    )
    XCTAssertEqual(
      try ProfileConfigInspector.contentKind(of: "proxies:\n  - name: DIRECT\n    type: direct\n"),
      .proxyProviderContent
    )
    XCTAssertThrowsError(try ProfileConfigInspector.contentKind(of: "payload: [DIRECT]\n")) { error in
      guard let formatError = error as? ProfileConfigFormatError,
            case .missingProxyDefinitions = formatError
      else {
        return XCTFail("Expected missing proxy definitions, got \(error).")
      }
    }
    XCTAssertEqual(
      try ProfileConfigInspector.contentKind(of: "payload:\n  - name: DIRECT\n    type: direct\n"),
      .proxyProviderContent
    )
    XCTAssertEqual(try ProfileConfigInspector.contentKind(of: shareLinks), .shareLinkList)
    XCTAssertEqual(try ProfileConfigInspector.contentKind(of: encodedLinks), .base64ShareLinkList)
  }

  func testCNDirectTemplateWritesDirectRulesBeforeMatchForProviderContent() throws {
    let source = "trojan://password@example.com:443?sni=example.com#Trojan%20Node\n"
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(generatedTemplate: .cnDirect)

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN-SUFFIX,local,DIRECT",
        "GEOSITE,private,DIRECT",
        "GEOIP,private,DIRECT,no-resolve",
        "GEOSITE,cn,DIRECT",
        "GEOIP,CN,DIRECT,no-resolve",
        "MATCH,Proxy",
      ]
    )
  }

  func testURIProviderContentUsesInternalProviderNameWhenProfileNameMatchesGroups() throws {
    let source = "trojan://password@example.com:443?sni=example.com#Trojan%20Node\n"

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/tmp/provider.txt",
      profileName: "Proxy",
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let proxyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Proxy" }))

    XCTAssertNil(providers["Proxy"])
    XCTAssertNotNil(providers["clashmax-subscription-provider"])
    XCTAssertEqual(proxyGroup["use"] as? [String], ["clashmax-subscription-provider"])
  }

  func testRuntimeConfigAppliesProviderContentSelectionOverride() throws {
    let source = """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#Provider%20Node%20A
    hysteria2://password@example.net:8443?sni=example.net&insecure=1#Provider%20Node%20B
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/Users/test/Library/Application Support/ClashMax/Runtime/provider.txt",
      profileName: "Sample Provider",
      overrides: .defaultForLaunch(secret: "secret-token"),
      selectionOverrides: ["Proxy": "Provider Node A"]
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let proxyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Proxy" }))

    XCTAssertEqual(proxyGroup["default-selected"] as? String, "Provider Node A")
    XCTAssertNil(proxyGroup["now"])
  }

  func testRuntimeConfigRejectsUnknownProviderContentSelectionOverride() throws {
    let source = """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#Provider%20Node%20A
    hysteria2://password@example.net:8443?sni=example.net&insecure=1#Provider%20Node%20B
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      providerContentPath: "/Users/test/Library/Application Support/ClashMax/Runtime/provider.txt",
      profileName: "Sample Provider",
      overrides: .defaultForLaunch(secret: "secret-token"),
      selectionOverrides: ["Proxy": "Missing Provider Node"]
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let proxyGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Proxy" }))

    XCTAssertNil(proxyGroup["default-selected"])
  }

  func testRuntimeConfigAllowsSelectionOverrideForDynamicProviderUseGroup() throws {
    let source = """
    proxy-providers:
      Remote:
        type: http
        url: https://example.com/sub.yaml
        path: ./remote.yaml
    proxy-groups:
      - name: MainGroup
        type: select
        use: [Remote]
        proxies: [Auto, DIRECT]
      - name: Auto
        type: url-test
        use: [Remote]
      - name: All Providers
        type: select
        include-all-providers: true
    rules:
      - MATCH,MainGroup
    """

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "secret-token"),
      selectionOverrides: ["MainGroup": "Provider Node A", "Auto": "Provider Node A", "All Providers": "Provider Node B"]
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let mainGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "MainGroup" }))
    let autoGroup = try XCTUnwrap(groups.first(where: { ($0["name"] as? String) == "Auto" }))

    XCTAssertEqual(mainGroup["default-selected"] as? String, "Provider Node A")
    XCTAssertNil(autoGroup["default-selected"])
    XCTAssertEqual(groups.first(where: { $0["name"] as? String == "All Providers" })?["default-selected"] as? String, "Provider Node B")
  }

  func testRuntimeSelectionOverridesUseProfileDefaultsWithoutUsingTheSharedCache() throws {
    let source = """
    profile:
      store-selected: true
      store-fake-ip: true
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [DIRECT, REJECT]
        default-selected: REJECT
        now: ignored
    """
    for (preferences, expected) in [(["Proxy": "DIRECT"], "DIRECT"), ([:], "REJECT"), (["Proxy": "Removed"], "REJECT")] {
      let result = try ConfigNormalizer().generateRuntimeConfig(
        from: source,
        overrides: .defaultForLaunch(secret: "secret-token"),
        selectionOverrides: preferences
      )
      let yaml = try XCTUnwrap(Yams.load(yaml: result.yaml) as? [String: Any])
      let profile = try XCTUnwrap(yaml["profile"] as? [String: Any])
      let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
      XCTAssertFalse(result.usesSharedSelectionCache)
      XCTAssertEqual(result.rawDefaultSelectionGroups, [])
      XCTAssertEqual(profile["store-selected"] as? Bool, false)
      XCTAssertEqual(profile["store-fake-ip"] as? Bool, true)
      XCTAssertEqual(groups.first?["default-selected"] as? String, expected)
      XCTAssertEqual(try ProfilePreviewBuilder().groups(from: result.yaml, profileName: "Fixture").first?.selected, expected)
    }
  }

  func testRawPatchesRetainFinalSayOverSharedCacheAndExplicitSelectorDefaults() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "Initial", payload: .rawYAML(RawYAMLPatchSettings(yaml: """
      proxy-groups:
        - {name: Old, type: select, proxies: [DIRECT], default-selected: DIRECT}
      """))),
      RuntimeSnippet(name: "Replace groups", payload: .rawYAML(RawYAMLPatchSettings(yaml: """
      proxy-groups:
        - {name: Proxy, type: select, proxies: [DIRECT, REJECT], default-selected: REJECT}
        - {name: Other, type: select, proxies: [DIRECT, REJECT]}
      """))),
      RuntimeSnippet(name: "Append group", payload: .rawYAML(RawYAMLPatchSettings(yaml: """
      proxy-groups:
        - {name: Extra, type: select, proxies: [DIRECT], default-selected: DIRECT}
      """, listStrategy: .append))),
    ]
    for explicitlyUseCache in [false, true] {
      if explicitlyUseCache {
        options.runtimeSnippets.append(RuntimeSnippet(name: "Shared cache", payload: .rawYAML(RawYAMLPatchSettings(yaml: "profile: {store-selected: true}"))))
      }
      let result = try ConfigNormalizer().generateRuntimeConfig(
        from: Self.minimalProfileSource,
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options,
        selectionOverrides: ["Proxy": "DIRECT", "Other": "REJECT"]
      )
      let yaml = try XCTUnwrap(Yams.load(yaml: result.yaml) as? [String: Any])
      let profile = try XCTUnwrap(yaml["profile"] as? [String: Any])
      let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
      XCTAssertEqual(profile["store-selected"] as? Bool, explicitlyUseCache)
      XCTAssertEqual(groups.first?["default-selected"] as? String, "REJECT")
      XCTAssertEqual(result.usesSharedSelectionCache, explicitlyUseCache)
      XCTAssertEqual(result.rawDefaultSelectionGroups, ["Proxy", "Extra"])
    }
  }

  func testRuntimeConfigMaterializesAdvancedYAMLWithoutDroppingProviderFields() throws {
    let source = """
    proxy-providers:
      BaseProvider: &baseProvider
        type: http
        url: https://example.com/sub.yaml
        path: ./base.yaml
        interval: 3600
        header:
          User-Agent: clash.meta
        filter: "HK|JP"
        exclude-filter: "expired"
        exclude-type: "direct"
        override:
          udp: true
          additional-prefix: "[Remote] "
        payload:
          - { name: Future Node, type: future-proxy, server: future.example, port: 443 }
      Remote:
        <<: *baseProvider
        path: ./remote.yaml
    proxy-groups:
      - name: Main
        type: select
        use: [Remote]
    rules:
      - MATCH,Main
    """

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: .defaultForLaunch(secret: "secret-token"))
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let remote = try XCTUnwrap(providers["Remote"] as? [String: Any])
    let header = try XCTUnwrap(remote["header"] as? [String: Any])
    let override = try XCTUnwrap(remote["override"] as? [String: Any])
    let payload = try XCTUnwrap(remote["payload"] as? [[String: Any]])

    XCTAssertEqual(remote["filter"] as? String, "HK|JP")
    XCTAssertEqual(remote["exclude-filter"] as? String, "expired")
    XCTAssertEqual(remote["exclude-type"] as? String, "direct")
    XCTAssertEqual(header["User-Agent"] as? String, "clash.meta")
    XCTAssertEqual(override["udp"] as? Bool, true)
    XCTAssertEqual(payload.first?["type"] as? String, "future-proxy")
  }

  func testRuntimeConfigAppliesTypedRuleOverlayWithoutMutatingSourceRules() throws {
    let source = """
    mixed-port: 7890
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - DOMAIN-SUFFIX,example.org,Proxy
      - MATCH,DIRECT
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "corp.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .match, policy: "Proxy"),
      ]
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN-SUFFIX,corp.example,DIRECT",
        "DOMAIN-SUFFIX,example.org,Proxy",
        "MATCH,DIRECT",
        "MATCH,Proxy",
      ]
    )
    XCTAssertTrue(source.contains("DOMAIN-SUFFIX,example.org,Proxy"))
    XCTAssertFalse(source.contains("corp.example"))
  }

  func testRuntimeConfigRendersFocusedManagedRuleTypes() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - MATCH,DIRECT
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .ruleSet, value: "RemoteRules", policy: "Proxy"),
        ManagedRuleOverlayRule(kind: .subRule, value: "NETWORK,tcp", policy: "tcp-sub"),
        ManagedRuleOverlayRule(kind: .srcGeoIP, value: "CN", policy: "DIRECT"),
        ManagedRuleOverlayRule(kind: .srcIPASN, value: "9808", policy: "DIRECT"),
        ManagedRuleOverlayRule(kind: .srcIPCIDR, value: "192.168.1.0/24", policy: "DIRECT"),
        ManagedRuleOverlayRule(kind: .srcIPSuffix, value: "192.168.1.1/24", policy: "DIRECT"),
        ManagedRuleOverlayRule(kind: .dstPort, value: "443", policy: "Proxy"),
        ManagedRuleOverlayRule(kind: .srcPort, value: "50000-50100", policy: "DIRECT"),
        ManagedRuleOverlayRule(kind: .inPort, value: "7890", policy: "Proxy"),
      ]
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "RULE-SET,RemoteRules,Proxy",
        "SUB-RULE,(NETWORK,tcp),tcp-sub",
        "SRC-GEOIP,CN,DIRECT",
        "SRC-IP-ASN,9808,DIRECT",
        "SRC-IP-CIDR,192.168.1.0/24,DIRECT",
        "SRC-IP-SUFFIX,192.168.1.1/24,DIRECT",
        "DST-PORT,443,Proxy",
        "SRC-PORT,50000-50100,DIRECT",
        "IN-PORT,7890,Proxy",
        "MATCH,DIRECT",
      ]
    )
    XCTAssertFalse(source.contains("RemoteRules"))
  }

  func testRuntimeConfigRejectsInvalidFocusedRuleValues() throws {
    var invalidCIDR = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    invalidCIDR.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .srcIPCIDR, value: "192.168.1.1", policy: "DIRECT"),
      ]
    )
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: invalidCIDR
      )
    ) { error in
      XCTAssertEqual(String(describing: error), String(localized: "Source IP CIDR must be a valid CIDR range."))
    }

    var invalidPort = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    invalidPort.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .dstPort, value: "70000", policy: "Proxy"),
      ]
    )
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: invalidPort
      )
    ) { error in
      XCTAssertEqual(
        String(describing: error),
        String(localized: "Port rule value must be a port or range between 1 and 65535.")
      )
    }

    var invalidSubRule = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    invalidSubRule.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .subRule, value: "DOMAIN,example.com", policy: "sub"),
      ]
    )
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: invalidSubRule
      )
    ) { error in
      XCTAssertEqual(String(describing: error), String(localized: "Sub-rule condition must be NETWORK,tcp or NETWORK,udp."))
    }
  }

  func testRuntimeConfigCanDisableProfileRulesBeforeAddingManagedRules() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - DOMAIN-SUFFIX,ads.example,REJECT
      - DOMAIN-SUFFIX,corp.example,Proxy
      - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
      - MATCH,DIRECT
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "trusted.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .match, policy: "Proxy"),
      ],
      disabledRuleMatchers: [
        ManagedRuleDisableMatcher(mode: .contains, pattern: "ads.example"),
        ManagedRuleDisableMatcher(mode: .exact, pattern: "MATCH,DIRECT"),
        ManagedRuleDisableMatcher(mode: .regex, pattern: #"IP-CIDR,10\."#),
      ]
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN-SUFFIX,trusted.example,DIRECT",
        "DOMAIN-SUFFIX,corp.example,Proxy",
        "MATCH,Proxy",
      ]
    )
    XCTAssertTrue(source.contains("DOMAIN-SUFFIX,ads.example,REJECT"))
  }

  func testRuntimeConfigCombinesGlobalAndProfileRuleOverlays() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - DOMAIN-SUFFIX,ads.example,REJECT
      - DOMAIN-SUFFIX,corp.example,Proxy
      - MATCH,DIRECT
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "global.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "global-after.example", policy: "Proxy"),
      ],
      disabledRuleMatchers: [
        ManagedRuleDisableMatcher(mode: .contains, pattern: "ads.example"),
      ]
    )
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      ruleOverlay: RuleOverlaySettings(
        enabled: true,
        prependRules: [
          ManagedRuleOverlayRule(kind: .domainSuffix, value: "profile.example", policy: "DIRECT"),
        ],
        appendRules: [
          ManagedRuleOverlayRule(kind: .match, policy: "Proxy"),
        ],
        disabledRuleMatchers: [
          ManagedRuleDisableMatcher(mode: .exact, pattern: "MATCH,DIRECT"),
        ]
      )
    )

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides, options: options)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN-SUFFIX,global.example,DIRECT",
        "DOMAIN-SUFFIX,profile.example,DIRECT",
        "DOMAIN-SUFFIX,corp.example,Proxy",
        "MATCH,Proxy",
        "DOMAIN-SUFFIX,global-after.example,Proxy",
      ]
    )
  }

  func testRuntimeConfigAppliesEnabledRuntimeSnippetsInOrder() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    dns:
      nameserver:
        - https://existing.example/dns-query
    rules:
      - DOMAIN-SUFFIX,ads.example,REJECT
      - MATCH,DIRECT
    """
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Disabled",
        enabled: false,
        payload: .rules(
          RuleOverlaySettings(
            enabled: true,
            prependRules: [
              ManagedRuleOverlayRule(kind: .domainSuffix, value: "disabled.example", policy: "DIRECT"),
            ]
          )
        )
      ),
      RuntimeSnippet(
        name: "DNS",
        payload: .dnsPatch(
          TunDNSSettings(
            fakeIPFilter: ["*.local"],
            nameserver: ["https://dns.example/dns-query"]
          )
        )
      ),
      RuntimeSnippet(
        name: "Rules A",
        payload: .rules(
          RuleOverlaySettings(
            enabled: true,
            prependRules: [
              ManagedRuleOverlayRule(kind: .domainSuffix, value: "a.example", policy: "DIRECT"),
            ],
            appendRules: [
              ManagedRuleOverlayRule(kind: .match, policy: "Proxy"),
            ],
            disabledRuleMatchers: [
              ManagedRuleDisableMatcher(mode: .contains, pattern: "ads.example"),
            ]
          )
        )
      ),
      RuntimeSnippet(
        name: "Rules B",
        payload: .rules(
          RuleOverlaySettings(
            enabled: true,
            prependRules: [
              ManagedRuleOverlayRule(kind: .domainSuffix, value: "b.example", policy: "Proxy"),
            ]
          )
        )
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(
      yaml["rules"] as? [String],
      [
        "DOMAIN-SUFFIX,a.example,DIRECT",
        "DOMAIN-SUFFIX,b.example,Proxy",
        "MATCH,DIRECT",
        "MATCH,Proxy",
      ]
    )
    XCTAssertEqual(dns["nameserver"] as? [String], ["https://existing.example/dns-query", "https://dns.example/dns-query"])
    XCTAssertEqual(dns["fake-ip-filter"] as? [String], ["*.local"])
  }

  func testRuntimeConfigKeepsAppManagedLaunchSettingsAfterRuntimeSnippets() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    tun:
      enable: false
      auto-redirect: true
    rules:
      - MATCH,DIRECT
    """
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.tunEnabled = true
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      external-controller: 0.0.0.0:9999
      secret: leaked
      tun:
        auto-redirect: true
      dns:
        listen: 0.0.0.0:53
      """
    )
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "DNS Patch",
        payload: .dnsPatch(
          TunDNSSettings(
            respectRules: true,
            nameserver: ["https://dns.example/dns-query"],
            // Mihomo refuses to start when respect-rules has no proxy-server-nameserver, and
            // TunDNSSettings.default supplies none, so the patch has to carry its own.
            proxyServerNameserver: ["https://doh.pub/dns-query"]
          )
        )
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(from: source, overrides: overrides, options: options)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])

    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
    XCTAssertEqual(yaml["secret"] as? String, "secret-token")
    XCTAssertEqual(tun["enable"] as? Bool, true)
    XCTAssertNil(tun["auto-redirect"])
    XCTAssertEqual(
      dns["nameserver"] as? [String],
      ["https://dns.example/dns-query", "https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"]
    )
    XCTAssertEqual(dns["respect-rules"] as? Bool, true)
    XCTAssertEqual(dns["proxy-server-nameserver"] as? [String], ["https://doh.pub/dns-query"])
  }

  // MARK: - DNS override (issue #16)

  func testRuntimeConfigEnablesDNSForSnippetDNSPatch() throws {
    // Without this, the patch lands in the YAML but Mihomo starts no DNS server and ignores it.
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Corp DNS",
        payload: .dnsPatch(TunDNSSettings(nameserver: ["https://corp.example/dns-query"]))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["nameserver"] as? [String], ["https://corp.example/dns-query"])
  }

  func testRuntimeConfigLeavesDNSDisabledWhenTheUserTurnedTheOverrideOff() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.dnsEnabled = false
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Corp DNS",
        payload: .dnsPatch(TunDNSSettings(nameserver: ["https://corp.example/dns-query"]))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: overrides,
      options: options
    )
    let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, false)
    XCTAssertEqual(dns["nameserver"] as? [String], ["https://corp.example/dns-query"])
  }

  func testRuntimeConfigOverridesProfileDNSDisableForSnippetPatch() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Corp DNS",
        payload: .dnsPatch(TunDNSSettings(useHosts: true))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: """
      \(Self.minimalProfileSource)
      dns:
        enable: false
        listen: 127.0.0.1:1053
      """,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])

    // The profile explicitly said `false`, but nothing else does — enable it so the patch is real.
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["use-hosts"] as? Bool, true)
    XCTAssertEqual(dns["listen"] as? String, "127.0.0.1:1053")
  }

  func testRuntimeConfigRejectsRespectRulesWithoutProxyServerNameserver() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Corp DNS",
        payload: .dnsPatch(TunDNSSettings(respectRules: true, nameserver: ["https://corp.example/dns-query"]))
      ),
    ]

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: Self.minimalProfileSource,
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options
      )
    ) { error in
      guard case let ConfigNormalizer.NormalizerError.invalidProfile(message) = error else {
        return XCTFail("Expected a DNS compatibility rejection, got \(error).")
      }
      XCTAssertEqual(message, DNSOverridePlanBuilder.respectRulesRequirement)
      // Issue #16 asks for a *specific* message when a DNS override is rejected, so assert what the
      // UI actually shows rather than only the associated value.
      XCTAssertEqual(UserFacingError.message(for: error), DNSOverridePlanBuilder.respectRulesRequirement)
    }
  }

  func testRuntimeConfigAcceptsRespectRulesWhenTheProfileSuppliesTheResolver() throws {
    // The snippet alone would be invalid; only the merged map knows the profile already has one.
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Corp DNS",
        payload: .dnsPatch(TunDNSSettings(respectRules: true))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: """
      \(Self.minimalProfileSource)
      dns:
        proxy-server-nameserver:
          - https://doh.pub/dns-query
      """,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["respect-rules"] as? Bool, true)
    XCTAssertEqual(dns["proxy-server-nameserver"] as? [String], ["https://doh.pub/dns-query"])
  }

  func testRuntimeConfigRejectsRespectRulesEvenWhenDNSStaysDisabled() throws {
    // Mihomo validates respect-rules before it looks at dns.enable, so an "inert" patch still
    // takes the whole core down.
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.dnsEnabled = false
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "Corp DNS", payload: .dnsPatch(TunDNSSettings(respectRules: true))),
    ]

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: Self.minimalProfileSource,
        overrides: overrides,
        options: options
      )
    )
  }

  func testDefaultDNSPatchSnippetGeneratesAConfigMihomoAccepts() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [RuntimeSnippet.defaultDNSPatchSnippet]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])

    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["respect-rules"] as? Bool, true)
    XCTAssertFalse((dns["proxy-server-nameserver"] as? [String] ?? []).isEmpty)
  }

  // MARK: - Sniffer (roadmap A1b)

  func testRuntimeConfigSniffsTLSAndHTTPWhenTheProfileSaysNothing() throws {
    // A connection opened straight to an IP carries no domain, so every DOMAIN-SUFFIX rule written
    // for it is structurally unreachable. Defaulting the sniffer on is what makes those rules able
    // to fire at all (roadmap A1).
    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])
    let sniff = try XCTUnwrap(sniffer["sniff"] as? [String: Any])

    XCTAssertEqual(sniffer["enable"] as? Bool, true)
    XCTAssertEqual(sniffer["override-destination"] as? Bool, true)
    XCTAssertEqual(Set(sniff.keys), ["TLS", "HTTP"])
    XCTAssertEqual((sniff["TLS"] as? [String: Any])?["ports"] as? [String], ["443", "8443"])
    XCTAssertEqual((sniff["HTTP"] as? [String: Any])?["ports"] as? [String], ["80", "8080-8880"])
    XCTAssertEqual(sniffer["skip-domain"] as? [String], ["Mijia Cloud", "+.push.apple.com"])
  }

  func testRuntimeConfigWritesSniffingOffRatherThanDroppingTheBlock() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "No Sniffing", payload: .sniffer(SnifferSettings(enabled: false))),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])

    // Off has to be written, not implied: an absent block is indistinguishable from a stale one.
    XCTAssertEqual(sniffer["enable"] as? Bool, false)
  }

  func testRuntimeConfigHonorsPerProtocolPortsFromASnippet() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "QUIC Sniffing",
        payload: .sniffer(
          SnifferSettings(
            protocols: [
              SnifferProtocolSettings(networkProtocol: .tls, ports: ["443"], overrideDestination: false),
              SnifferProtocolSettings(networkProtocol: .quic, ports: ["443", "8443"]),
            ]
          )
        )
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])
    let sniff = try XCTUnwrap(sniffer["sniff"] as? [String: Any])

    XCTAssertEqual(Set(sniff.keys), ["TLS", "QUIC"], "A snippet's sniff map replaces the default one")
    XCTAssertEqual((sniff["TLS"] as? [String: Any])?["override-destination"] as? Bool, false)
    XCTAssertEqual((sniff["QUIC"] as? [String: Any])?["ports"] as? [String], ["443", "8443"])
    XCTAssertEqual(sniffer["enable"] as? Bool, true, "The app-managed baseline still supplies enable")
  }

  func testRuntimeConfigKeepsASubscriptionsOwnSnifferWhenNoSnippetTouchesIt() throws {
    let output = try ConfigNormalizer().runtimeConfig(
      from: """
      \(Self.minimalProfileSource)
      sniffer:
        enable: true
        sniff:
          QUIC:
            ports: [443]
        skip-domain:
          - Mijia Cloud
      """,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])
    let sniff = try XCTUnwrap(sniffer["sniff"] as? [String: Any])

    XCTAssertEqual(Set(sniff.keys), ["QUIC"], "The profile's own sniffer is not silently replaced")
    XCTAssertNil(sniffer["override-destination"], "Nor is the app default folded into it")
    XCTAssertEqual(sniffer["skip-domain"] as? [String], ["Mijia Cloud"])
  }

  func testRuntimeConfigPatchesASubscriptionsSnifferInPlace() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Keep Push Direct",
        payload: .sniffer(SnifferSettings(overrideDestination: false, skipDomain: ["+.push.apple.com"]))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: """
      \(Self.minimalProfileSource)
      sniffer:
        enable: true
        force-dns-mapping: true
        sniff:
          QUIC:
            ports: [443]
        skip-domain:
          - Mijia Cloud
      """,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])
    let sniff = try XCTUnwrap(sniffer["sniff"] as? [String: Any])

    XCTAssertEqual(sniffer["override-destination"] as? Bool, false)
    XCTAssertEqual(sniffer["force-dns-mapping"] as? Bool, true, "A key the snippet does not set survives")
    XCTAssertEqual(Set(sniff.keys), ["QUIC"], "So does the profile's own sniff map")
    XCTAssertEqual(sniffer["skip-domain"] as? [String], ["Mijia Cloud", "+.push.apple.com"], "Exception lists merge")
  }

  func testRuntimeConfigRejectsASnifferSnippetTheCoreWouldAcceptAndThenIgnore() {
    // `mihomo -t` accepts every one of these and sniffs nothing, which looks exactly like a working
    // sniffer from outside (measured against the bundled v1.19.29 on 2026-08-15).
    let invalidPatches: [SnifferSettings] = [
      SnifferSettings(protocols: [SnifferProtocolSettings(networkProtocol: .tls, ports: ["9000-100"])]),
      SnifferSettings(protocols: [SnifferProtocolSettings(networkProtocol: .tls, ports: ["70000"])]),
      SnifferSettings(skipSourceAddress: ["not-an-ip"]),
    ]

    for patch in invalidPatches {
      var options = RuntimeConfigOptions.default
      options.runtimeSnippets = [RuntimeSnippet(name: "Bad Sniffer", payload: .sniffer(patch))]
      XCTAssertThrowsError(
        try ConfigNormalizer().runtimeConfig(
          from: Self.minimalProfileSource,
          overrides: .defaultForLaunch(secret: "secret-token"),
          options: options
        ),
        "Expected \(patch) to be rejected"
      )
    }
  }

  func testRuntimeConfigLeavesAnInertProfileSnifferAloneButRejectsTheSameThingFromASnippet() throws {
    let inertProfile = """
    \(Self.minimalProfileSource)
    sniffer:
      enable: true
      sniff: {}
    """

    // Not ClashMax's block to reject — passing it through as authored is the honest thing to do,
    // and A1c is what tells the user their sniffer is inert.
    let output = try ConfigNormalizer().runtimeConfig(
      from: inertProfile,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])
    XCTAssertEqual(sniffer["enable"] as? Bool, true)

    // The same shape asked for by the user is refused, because we can say so before it runs.
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "Inert", payload: .sniffer(SnifferSettings(enabled: true))),
    ]
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: """
        \(Self.minimalProfileSource)
        sniffer:
          enable: false
        """,
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options
      )
    )
  }

  func testDisabledSnifferSnippetDoesNotReachTheRuntimeConfig() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "Off", enabled: false, payload: .sniffer(SnifferSettings(enabled: false))),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let sniffer = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["sniffer"] as? [String: Any])

    XCTAssertEqual(sniffer["enable"] as? Bool, true)
  }

  // MARK: - Raw YAML snippets (ROADMAP INV-2)

  /// The whole point of the payload: the legacy per-profile merge runs *before* ClashMax writes its
  /// managed keys, so it could never reach these. A raw snippet runs after them.
  func testRawYAMLSnippetOverridesAppManagedKeys() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Advanced",
        payload: .rawYAML(RawYAMLPatchSettings(yaml: """
        mode: global
        ipv6: true
        log-level: debug
        tun:
          enable: true
          stack: gvisor
        dns:
          enable: true
          enhanced-mode: redir-host
        """))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])
    let dns = try XCTUnwrap(yaml["dns"] as? [String: Any])

    XCTAssertEqual(yaml["mode"] as? String, "global", "overrides.mode is .rule")
    XCTAssertEqual(yaml["ipv6"] as? Bool, true, "overrides.ipv6Enabled is false")
    XCTAssertEqual(yaml["log-level"] as? String, "debug")
    XCTAssertEqual(tun["enable"] as? Bool, true, "overrides.tunEnabled is false")
    XCTAssertEqual(tun["stack"] as? String, "gvisor")
    XCTAssertEqual(dns["enable"] as? Bool, true)
    XCTAssertEqual(dns["enhanced-mode"] as? String, "redir-host")
  }

  /// §2.4: keys ClashMax has no UI for at all must be reachable without the app growing a switch.
  func testRawYAMLSnippetWritesKeysTheAppHasNoSettingFor() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Advanced",
        payload: .rawYAML(RawYAMLPatchSettings(yaml: """
        tcp-concurrent: true
        global-client-fingerprint: chrome
        keep-alive-interval: 15
        find-process-mode: always
        ntp:
          enable: true
          server: time.apple.com
        """))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(yaml["tcp-concurrent"] as? Bool, true)
    XCTAssertEqual(yaml["global-client-fingerprint"] as? String, "chrome")
    XCTAssertEqual(yaml["keep-alive-interval"] as? Int, 15)
    XCTAssertEqual(yaml["find-process-mode"] as? String, "always")
    XCTAssertEqual((yaml["ntp"] as? [String: Any])?["server"] as? String, "time.apple.com")
  }

  func testRawYAMLSnippetCannotMoveTheControlChannelOrTheInboundPort() throws {
    for yaml in ["mixed-port: 1080", "external-controller: 0.0.0.0:9090", "secret: hunter2"] {
      var options = RuntimeConfigOptions.default
      options.runtimeSnippets = [
        RuntimeSnippet(name: "Reserved", payload: .rawYAML(RawYAMLPatchSettings(yaml: yaml))),
      ]
      XCTAssertThrowsError(
        try ConfigNormalizer().runtimeConfig(
          from: Self.minimalProfileSource,
          overrides: .defaultForLaunch(secret: "secret-token"),
          options: options
        ),
        "Expected \(yaml) to be refused"
      )
    }

    // The check is re-run here rather than trusted from the editor, because a snippet can also
    // arrive from a restored backup written by a build that reserved fewer keys.
    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token")
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    XCTAssertEqual(yaml["mixed-port"] as? Int, 7890)
    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
  }

  func testRawYAMLSnippetListStrategyDecidesWhetherAListIsReplacedOrAppended() throws {
    let source = """
    \(Self.minimalProfileSource)
    dns:
      enable: true
      nameserver:
        - 223.5.5.5
    """

    func nameservers(_ strategy: RawYAMLPatchListStrategy) throws -> [String] {
      var options = RuntimeConfigOptions.default
      options.runtimeSnippets = [
        RuntimeSnippet(
          name: "Resolvers",
          payload: .rawYAML(RawYAMLPatchSettings(
            yaml: "dns:\n  nameserver:\n    - 1.1.1.1\n",
            listStrategy: strategy
          ))
        ),
      ]
      let output = try ConfigNormalizer().runtimeConfig(
        from: source,
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options
      )
      let dns = try XCTUnwrap(try (Yams.load(yaml: output) as? [String: Any])?["dns"] as? [String: Any])
      return try XCTUnwrap(dns["nameserver"] as? [String])
    }

    // Replace is the only strategy that can shorten a list — "exactly this resolver" has to be
    // sayable, which the legacy append-only merge never allowed.
    XCTAssertEqual(try nameservers(.replace), ["1.1.1.1"])
    XCTAssertEqual(try nameservers(.append), ["223.5.5.5", "1.1.1.1"])
  }

  func testRawYAMLSnippetsMergeInOrderSoTheLastOneWins() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(name: "First", payload: .rawYAML(RawYAMLPatchSettings(yaml: "tcp-concurrent: false"))),
      RuntimeSnippet(name: "Second", payload: .rawYAML(RawYAMLPatchSettings(yaml: "tcp-concurrent: true"))),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(yaml["tcp-concurrent"] as? Bool, true)
  }

  func testRawYAMLSnippetIsStillCheckedAgainstDNSCompatibility() {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Respect Without Proxy Server",
        payload: .rawYAML(RawYAMLPatchSettings(yaml: """
        dns:
          enable: true
          respect-rules: true
        """))
      ),
    ]

    // The patch runs before the final DNS check on purpose: what Mihomo reads is what gets checked.
    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: Self.minimalProfileSource,
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options
      )
    )
  }

  func testDisabledRawYAMLSnippetDoesNotReachTheRuntimeConfig() throws {
    var options = RuntimeConfigOptions.default
    options.runtimeSnippets = [
      RuntimeSnippet(
        name: "Off",
        enabled: false,
        payload: .rawYAML(RawYAMLPatchSettings(yaml: "mode: global"))
      ),
    ]

    let output = try ConfigNormalizer().runtimeConfig(
      from: Self.minimalProfileSource,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])

    XCTAssertEqual(yaml["mode"] as? String, "rule")
  }

  private static let minimalProfileSource = """
  proxies:
    - name: Direct
      type: direct
  proxy-groups:
    - name: Proxy
      type: select
      proxies: [Direct, DIRECT]
  rules:
    - MATCH,DIRECT
  """

  func testRuntimeSnippetYAMLPatchParserAcceptsOnlyDNSWhitelist() throws {
    let settings = try RuntimeSnippetYAMLPatchParser.dnsPatch(
      from: """
      dns:
        respect-rules: true
        use-system-hosts: false
        fake-ip-filter:
          - "*.local"
        nameserver:
          - https://dns.example/dns-query
        nameserver-policy:
          "+.corp.example": https://corp.example/dns-query
        hosts:
          printer.local: 192.168.1.50
        fallback-filter:
          geoip: true
          geoip-code: CN
          domain:
            - "+.blocked.example"
      """
    )

    XCTAssertEqual(settings.respectRules, true)
    XCTAssertEqual(settings.useSystemHosts, false)
    XCTAssertEqual(settings.fakeIPFilter, ["*.local"])
    XCTAssertEqual(settings.nameserver, ["https://dns.example/dns-query"])
    XCTAssertEqual(settings.nameserverPolicy["+.corp.example"], "https://corp.example/dns-query")
    XCTAssertEqual(settings.hosts["printer.local"], "192.168.1.50")
    XCTAssertEqual(settings.fallbackFilter.geoIP, true)
    XCTAssertEqual(settings.fallbackFilter.geoIPCode, "CN")

    for unsafePatch in [
      "script: {}\n",
      "listeners: []\n",
      "mixed-port: 9999\n",
      "proxies: []\n",
      "proxy-groups: []\n",
      "tun:\n  enable: true\n",
      "dns:\n  listen: 0.0.0.0:53\n",
      "dns:\n  fallback-filter:\n    script: true\n",
    ] {
      XCTAssertThrowsError(try RuntimeSnippetYAMLPatchParser.dnsPatch(from: unsafePatch))
    }
  }

  func testRuntimeConfigAppliesSubscriptionRuntimeMergeBeforeAppOverrides() throws {
    let source = """
    proxies:
      - name: Direct
        type: direct
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Direct, DIRECT]
    rules:
      - MATCH,DIRECT
    tun:
      enable: false
      auto-redirect: true
    """
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(
      runtimeMergeYAML: """
      external-controller: 0.0.0.0:9999
      secret: leaked
      proxies:
        - name: Runtime Proxy
          type: http
          server: runtime.example
          port: 8080
      proxy-groups:
        - name: Runtime Select
          type: select
          proxies: [Runtime Proxy, DIRECT]
      rules:
        - DOMAIN-SUFFIX,merge.example,Runtime Select
      tun:
        auto-redirect: true
      """
    )

    let output = try ConfigNormalizer().runtimeConfig(
      from: source,
      overrides: .defaultForLaunch(secret: "secret-token"),
      options: options
    )
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let proxies = try XCTUnwrap(yaml["proxies"] as? [[String: Any]])
    let groups = try XCTUnwrap(yaml["proxy-groups"] as? [[String: Any]])
    let tun = try XCTUnwrap(yaml["tun"] as? [String: Any])

    XCTAssertEqual(yaml["external-controller"] as? String, "127.0.0.1:9097")
    XCTAssertEqual(yaml["secret"] as? String, "secret-token")
    XCTAssertTrue(proxies.contains { $0["name"] as? String == "Direct" })
    XCTAssertTrue(proxies.contains { $0["name"] as? String == "Runtime Proxy" })
    XCTAssertTrue(groups.contains { $0["name"] as? String == "Proxy" })
    XCTAssertTrue(groups.contains { $0["name"] as? String == "Runtime Select" })
    XCTAssertEqual(yaml["rules"] as? [String], ["MATCH,DIRECT", "DOMAIN-SUFFIX,merge.example,Runtime Select"])
    XCTAssertNil(tun["auto-redirect"])
  }

  func testRuntimeConfigRejectsInvalidSubscriptionRuntimeMerge() throws {
    var options = RuntimeConfigOptions.default
    options.subscriptionProviderOptions = SubscriptionProviderOptions(runtimeMergeYAML: "proxies: [")

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: .defaultForLaunch(secret: "secret-token"),
        options: options
      )
    ) { error in
      XCTAssertTrue(String(describing: error).contains("Runtime merge YAML parse error"))
    }
  }

  func testRuntimeConfigRejectsInvalidRuleOverlay() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "bad,example", policy: "DIRECT"),
      ]
    )

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: overrides
      )
    ) { error in
      XCTAssertEqual(
        String(describing: error),
        String(localized: "Rule value cannot contain commas or line breaks.")
      )
    }
  }

  func testRuntimeConfigRejectsInvalidDisabledRuleMatcher() throws {
    var overrides = RuntimeOverrides.defaultForLaunch(secret: "secret-token")
    overrides.ruleOverlay = RuleOverlaySettings(
      enabled: true,
      disabledRuleMatchers: [
        ManagedRuleDisableMatcher(mode: .regex, pattern: "["),
      ]
    )

    XCTAssertThrowsError(
      try ConfigNormalizer().runtimeConfig(
        from: "proxies: []\nproxy-groups: []\nrules: []\n",
        overrides: overrides
      )
    ) { error in
      XCTAssertEqual(
        String(describing: error),
        String(localized: "Disabled rule regex is invalid.")
      )
    }
  }

  func testRuleMatchSimulatorSkipsCandidateProviderForEmptyInput() throws {
    var providerCallCount = 0

    let trace = RuleMatchSimulator().simulate(input: RuleMatchSimulationInput()) {
      providerCallCount += 1
      return [
        RuntimeRuleCandidate(
          rule: RuntimeRule(index: 1, type: "MATCH", payload: "", policy: "Proxy"),
          source: .runtimeProfile
        ),
      ]
    }

    XCTAssertEqual(trace.outcome, .noMatch)
    XCTAssertEqual(providerCallCount, 0)
  }

  func testRuleMatchSimulatorInvokesCandidateProviderForNonEmptyInput() throws {
    var providerCallCount = 0

    let trace = RuleMatchSimulator().simulate(input: RuleMatchSimulationInput(destination: "api.example.com")) {
      providerCallCount += 1
      return [
        RuntimeRuleCandidate(
          rule: RuntimeRule(index: 1, type: "DOMAIN-SUFFIX", payload: "example.com", policy: "DIRECT"),
          source: .runtimeProfile
        ),
      ]
    }

    guard case let .matched(rule) = trace.outcome else {
      return XCTFail("Expected local rule match, got \(trace.outcome)")
    }
    XCTAssertEqual(providerCallCount, 1)
    XCTAssertEqual(rule.policy, "DIRECT")
  }

  func testRuleMatchSimulatorOrdersLazyCandidatesByRuleIndex() throws {
    let trace = RuleMatchSimulator().simulate(input: RuleMatchSimulationInput(destination: "api.example.com")) {
      [
        RuntimeRuleCandidate(
          rule: RuntimeRule(index: 3, type: "MATCH", payload: "", policy: "Proxy"),
          source: .runtimeProfile
        ),
        RuntimeRuleCandidate(
          rule: RuntimeRule(index: 1, type: "DOMAIN-SUFFIX", payload: "example.com", policy: "DIRECT"),
          source: .globalPrepend
        ),
      ]
    }

    guard case let .matched(rule) = trace.outcome else {
      return XCTFail("Expected local rule match, got \(trace.outcome)")
    }
    XCTAssertEqual(rule.index, 1)
    XCTAssertEqual(rule.policy, "DIRECT")
    XCTAssertEqual(trace.source, .globalPrepend)
  }

  func testRuleMatchSimulatorUsesRuleOrderBeforeMatchFallback() throws {
    let rules = [
      RuntimeRule(index: 1, type: "DOMAIN-SUFFIX", payload: "example.com", policy: "DIRECT"),
      RuntimeRule(index: 2, type: "DOMAIN-KEYWORD", payload: "example", policy: "Proxy"),
      RuntimeRule(index: 3, type: "MATCH", payload: "", policy: "Proxy"),
    ]

    let outcome = RuleMatchSimulator().simulate(target: "api.example.com", rules: rules)

    guard case let .matched(rule) = outcome else {
      return XCTFail("Expected local rule match, got \(outcome)")
    }
    XCTAssertEqual(rule.index, 1)
    XCTAssertEqual(rule.policy, "DIRECT")
  }

  func testRuleMatchSimulatorMatchesIPCIDRNetworks() throws {
    let rules = [
      RuntimeRule(index: 1, type: "IP-CIDR", payload: "10.0.0.0/8", policy: "DIRECT"),
      RuntimeRule(index: 2, type: "IP-CIDR6", payload: "fd00::/8", policy: "DIRECT"),
      RuntimeRule(index: 3, type: "MATCH", payload: "", policy: "Proxy"),
    ]

    let ipv4Outcome = RuleMatchSimulator().simulate(target: "10.1.2.3", rules: rules)
    let ipv6Outcome = RuleMatchSimulator().simulate(target: "fd12::1", rules: rules)
    let missOutcome = RuleMatchSimulator().simulate(target: "11.1.2.3", rules: rules)

    guard case let .matched(ipv4Rule) = ipv4Outcome else {
      return XCTFail("Expected IPv4 CIDR rule match, got \(ipv4Outcome)")
    }
    guard case let .matched(ipv6Rule) = ipv6Outcome else {
      return XCTFail("Expected IPv6 CIDR rule match, got \(ipv6Outcome)")
    }
    guard case let .matched(missRule) = missOutcome else {
      return XCTFail("Expected fallback rule match, got \(missOutcome)")
    }
    XCTAssertEqual(ipv4Rule.index, 1)
    XCTAssertEqual(ipv6Rule.index, 2)
    XCTAssertEqual(missRule.index, 3)
  }

  func testRuleMatchSimulatorSupportsProcessRules() throws {
    let rules = [
      RuntimeRule(index: 1, type: "PROCESS-NAME", payload: "Safari", policy: "DIRECT"),
      RuntimeRule(index: 2, type: "MATCH", payload: "", policy: "Proxy"),
    ]

    let outcome = RuleMatchSimulator().simulate(target: "/Applications/Safari.app", rules: rules)

    guard case let .matched(rule) = outcome else {
      return XCTFail("Expected process rule match, got \(outcome)")
    }
    XCTAssertEqual(rule.type, "PROCESS-NAME")
    XCTAssertEqual(rule.policy, "DIRECT")
  }

  func testRuleMatchSimulatorSupportsSourceCIDRAndPortRules() throws {
    let candidates = [
      RuntimeRuleCandidate(
        rule: RuntimeRule(index: 1, type: "SRC-IP-CIDR", payload: "192.168.1.0/24", policy: "DIRECT"),
        source: .globalPrepend
      ),
      RuntimeRuleCandidate(
        rule: RuntimeRule(index: 2, type: "DST-PORT", payload: "443", policy: "Proxy"),
        source: .profilePrepend
      ),
      RuntimeRuleCandidate(
        rule: RuntimeRule(index: 3, type: "SRC-PORT", payload: "50000-50100", policy: "DIRECT"),
        source: .runtimeProfile
      ),
      RuntimeRuleCandidate(
        rule: RuntimeRule(index: 4, type: "IN-PORT", payload: "7890", policy: "Proxy"),
        source: .profileAppend
      ),
      RuntimeRuleCandidate(
        rule: RuntimeRule(index: 5, type: "MATCH", payload: "", policy: "Fallback"),
        source: .globalAppend
      ),
    ]
    let simulator = RuleMatchSimulator()

    let sourceTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "example.com", sourceIP: "192.168.1.44"),
      candidates: candidates
    )
    let destinationPortTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "example.com", destinationPort: "443"),
      candidates: Array(candidates.dropFirst())
    )
    let sourcePortTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "example.com", sourcePort: "50010"),
      candidates: Array(candidates.dropFirst(2))
    )
    let inboundPortTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "example.com", inboundPort: "7890"),
      candidates: Array(candidates.dropFirst(3))
    )

    guard case let .matched(sourceRule) = sourceTrace.outcome else { return XCTFail("Expected source CIDR match") }
    guard case let .matched(destinationPortRule) = destinationPortTrace.outcome else { return XCTFail("Expected destination port match") }
    guard case let .matched(sourcePortRule) = sourcePortTrace.outcome else { return XCTFail("Expected source port match") }
    guard case let .matched(inboundPortRule) = inboundPortTrace.outcome else { return XCTFail("Expected inbound port match") }

    XCTAssertEqual(sourceRule.type, "SRC-IP-CIDR")
    XCTAssertEqual(sourceTrace.source, .globalPrepend)
    XCTAssertEqual(destinationPortRule.type, "DST-PORT")
    XCTAssertEqual(destinationPortTrace.source, .profilePrepend)
    XCTAssertEqual(sourcePortRule.type, "SRC-PORT")
    XCTAssertEqual(inboundPortRule.type, "IN-PORT")
  }

  func testRuleCandidateBuilderFiltersOnlyMatchingRulesFromEnabledOverlays() {
    let rules = [
      "DOMAIN,keep.example,Proxy",
      "DOMAIN,café.example,REJECT",
      "  DOMAIN,exact.example,DIRECT  ",
      "DOMAIN,exact.example,DIRECT2",
      "DOMAIN,ads1.example,REJECT",
      "DOMAIN,ads2.example,REJECT",
      "MATCH,DIRECT",
    ]
    let candidates = RuntimeRuleCandidateBuilder.candidates(
      globalOverlay: RuleOverlaySettings(enabled: true, disabledRuleMatchers: [
        .init(mode: .contains, pattern: "CAFE"),
        .init(mode: .exact, pattern: "domain,exact.example,direct"),
      ]),
      profileOverlay: RuleOverlaySettings(enabled: false, disabledRuleMatchers: [
        .init(mode: .contains, pattern: "keep.example"),
      ]),
      snippetOverlay: RuleOverlaySettings(enabled: true, disabledRuleMatchers: [
        .init(mode: .regex, pattern: "["),
        .init(mode: .regex, pattern: ""),
        .init(mode: .regex, pattern: #"^domain,ADS\d\.example,reject$"#),
      ]),
      runtimeRules: rules.enumerated().map { RuntimeRuleParser.parse(raw: $0.element, index: $0.offset + 1) }
    )

    XCTAssertEqual(candidates.map(\.rule.raw), [rules[0], rules[3], rules[6]])
    XCTAssertEqual(candidates.map(\.rule.index), [1, 2, 3])
  }

  func testRuleCandidateBuilderPreservesOverlaySources() throws {
    let globalOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "global-pre.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "global-append.example", policy: "DIRECT"),
      ]
    )
    let profileOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "profile-pre.example", policy: "Proxy"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "profile-append.example", policy: "Proxy"),
      ]
    )
    let snippetOverlay = RuleOverlaySettings(
      enabled: true,
      prependRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "snippet-pre.example", policy: "DIRECT"),
      ],
      appendRules: [
        ManagedRuleOverlayRule(kind: .domainSuffix, value: "snippet-append.example", policy: "DIRECT"),
      ]
    )
    let runtimeRule = RuntimeRule(
      index: 99,
      type: "DOMAIN-SUFFIX",
      payload: "runtime.example",
      policy: "Proxy",
      raw: "DOMAIN-SUFFIX,runtime.example,Proxy"
    )

    let candidates = RuntimeRuleCandidateBuilder.candidates(
      globalOverlay: globalOverlay,
      profileOverlay: profileOverlay,
      snippetOverlay: snippetOverlay,
      runtimeRules: [runtimeRule]
    )

    XCTAssertEqual(
      candidates.map(\.source),
      [
        .globalPrepend,
        .profilePrepend,
        .runtimeSnippetPrepend,
        .runtimeProfile,
        .profileAppend,
        .globalAppend,
        .runtimeSnippetAppend,
      ]
    )
    XCTAssertEqual(candidates.map(\.rule.index), [1, 2, 3, 4, 5, 6, 7])

    let simulator = RuleMatchSimulator()
    let matches: [(String, RuntimeRuleSource)] = [
      ("api.global-pre.example", .globalPrepend),
      ("api.profile-pre.example", .profilePrepend),
      ("api.snippet-pre.example", .runtimeSnippetPrepend),
      ("api.runtime.example", .runtimeProfile),
      ("api.profile-append.example", .profileAppend),
      ("api.global-append.example", .globalAppend),
      ("api.snippet-append.example", .runtimeSnippetAppend),
    ]
    for (destination, expectedSource) in matches {
      let trace = simulator.simulate(
        input: RuleMatchSimulationInput(destination: destination),
        candidates: candidates
      )
      guard case .matched = trace.outcome else {
        return XCTFail("Expected \(destination) to match a local candidate.")
      }
      XCTAssertEqual(trace.source, expectedSource)
    }
  }

  func testRuleMatchSimulatorTracesMihomoEvaluatedProvidersAndSubRules() throws {
    let ruleSet = RuntimeRuleCandidate(
      rule: RuntimeRule(index: 1, type: "RULE-SET", payload: "RemoteRules", policy: "Proxy"),
      source: .profilePrepend
    )
    let subRule = RuntimeRuleCandidate(
      rule: RuntimeRuleParser.parse(raw: "SUB-RULE,(NETWORK,tcp),tcp-sub", index: 2),
      source: .profileAppend
    )
    let simulator = RuleMatchSimulator()

    let providerTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "chat.openai.com"),
      candidates: [ruleSet]
    )
    let subRuleTrace = simulator.simulate(
      input: RuleMatchSimulationInput(destination: "example.com"),
      candidates: [subRule]
    )

    guard case .mihomoOnly = providerTrace.outcome else { return XCTFail("Expected RULE-SET to be Mihomo-evaluated") }
    guard case .mihomoOnly = subRuleTrace.outcome else { return XCTFail("Expected SUB-RULE to be Mihomo-evaluated") }
    XCTAssertEqual(providerTrace.source, .profilePrepend)
    XCTAssertEqual(providerTrace.provider, "RemoteRules")
    XCTAssertEqual(providerTrace.policy, "Proxy")
    XCTAssertEqual(subRuleTrace.rule?.payload, "NETWORK,tcp")
    XCTAssertEqual(subRuleTrace.policy, "tcp-sub")
    XCTAssertEqual(subRuleTrace.source, .profileAppend)
  }

  func testRuleExplanationBuilderExplainsDomainCIDRProcessProviderAndMatchRules() throws {
    let rules = [
      RuntimeRule(index: 1, type: "DOMAIN-SUFFIX", payload: "example.com", policy: "Proxy"),
      RuntimeRule(index: 2, type: "IP-CIDR", payload: "10.0.0.0/8", policy: "DIRECT"),
      RuntimeRule(index: 3, type: "PROCESS-NAME", payload: "Safari", policy: "DIRECT"),
      RuntimeRule(index: 4, type: "RULE-SET", payload: "OpenAI", policy: "Proxy"),
      RuntimeRule(index: 5, type: "MATCH", payload: "", policy: "Fallback"),
    ]
    let builder = RuleExplanationBuilder()

    let domain = builder.explanation(
      for: ConnectionSnapshot(id: "domain", network: "tcp", host: "api.example.com", upload: 0, download: 0, chain: ["Proxy"], rule: "DOMAIN-SUFFIX", rulePayload: "example.com"),
      rules: rules
    )
    let cidr = builder.explanation(
      for: ConnectionSnapshot(id: "cidr", network: "tcp", host: "10.1.2.3", destinationIP: "10.1.2.3", upload: 0, download: 0, chain: ["DIRECT"], rule: "IP-CIDR", rulePayload: "10.0.0.0/8"),
      rules: rules
    )
    let process = builder.explanation(
      for: ConnectionSnapshot(id: "process", network: "tcp", host: "17.253.144.10", processName: "Safari", upload: 0, download: 0, chain: ["DIRECT"], rule: "PROCESS-NAME", rulePayload: "Safari"),
      rules: rules
    )
    let providerOnly = builder.explanation(
      for: ConnectionSnapshot(id: "ruleset", network: "tcp", host: "chat.openai.com", upload: 0, download: 0, chain: ["Proxy"], rule: "RULE-SET", rulePayload: "OpenAI"),
      rules: [RuntimeRule(index: 1, type: "RULE-SET", payload: "OpenAI", policy: "Proxy")]
    )
    let match = builder.explanation(
      for: ConnectionSnapshot(id: "match", network: "tcp", host: "fallback.test", upload: 0, download: 0, chain: ["Fallback"], rule: "MATCH"),
      rules: [RuntimeRule(index: 1, type: "MATCH", payload: "", policy: "Fallback")]
    )
    let empty = builder.explanation(
      for: ConnectionSnapshot(id: "empty", network: "tcp", host: "empty.test", upload: 0, download: 0, chain: [], rule: nil),
      rules: []
    )

    guard case let .matched(domainRule) = domain.localOutcome else { return XCTFail("Expected domain match") }
    guard case let .matched(cidrRule) = cidr.localOutcome else { return XCTFail("Expected CIDR match") }
    guard case let .matched(processRule) = process.localOutcome else { return XCTFail("Expected process match") }
    guard case .mihomoOnly = providerOnly.localOutcome else { return XCTFail("Expected Mihomo-only provider match") }
    guard case let .matched(matchRule) = match.localOutcome else { return XCTFail("Expected MATCH fallback") }
    guard case .noMatch = empty.localOutcome else { return XCTFail("Expected empty runtime no match") }

    XCTAssertEqual(domainRule.type, "DOMAIN-SUFFIX")
    XCTAssertEqual(cidrRule.type, "IP-CIDR")
    XCTAssertEqual(processRule.type, "PROCESS-NAME")
    XCTAssertEqual(matchRule.type, "MATCH")
  }

  func testRuleExplanationPrefersFirstSpecificInputOverEarlierFallbacks() {
    let builder = RuleExplanationBuilder()
    let connection = ConnectionSnapshot(
      id: "named", network: "tcp", host: "api.example.com", remoteDestinationIP: "192.0.2.1",
      upload: 0, download: 0, chain: ["Proxy"], rule: "DomainSuffix"
    )
    let ip = RuntimeRule(index: 1, type: "IPCIDR", payload: "192.0.2.0/24", policy: "DIRECT")
    let domain = RuntimeRule(index: 2, type: "DomainSuffix", payload: "example.com", policy: "Proxy")
    let both = builder.explanation(for: connection, rules: [ip, domain])
    XCTAssertEqual(both.localOutcome, .matched(domain))
    XCTAssertEqual(both.simulationInput.destination, "api.example.com")

    for fallback in [
      RuntimeRule(index: 2, type: "Match", payload: "", policy: "Fallback"),
      RuntimeRule(index: 2, type: "RuleSet", payload: "Remote", policy: "Proxy"),
    ] {
      let result = builder.explanation(for: connection, rules: [ip, fallback])
      XCTAssertEqual(result.localOutcome, .matched(ip))
      XCTAssertEqual(result.simulationInput.destination, "192.0.2.1")
      XCTAssertEqual(result.chosenPolicy, "DIRECT")
    }
  }

  /// Mihomo reports `chains` outbound-first, so when the local simulator cannot place the rule the
  /// policy it chose is the end of the chain (the group the rule named), not the node at its start.
  func testRuleExplanationFallbackPolicyIsTheRulesGroupNotTheExitNode() {
    let explanation = RuleExplanationBuilder().explanation(
      for: ConnectionSnapshot(
        id: "provider", network: "tcp", host: "chat.openai.com", upload: 0, download: 0,
        chain: ["JP 01", "Auto", "Proxy"], rule: "RULE-SET", rulePayload: "OpenAI"
      ),
      rules: [RuntimeRule(index: 1, type: "RULE-SET", payload: "OpenAI", policy: "Proxy")]
    )

    XCTAssertEqual(explanation.chosenPolicy, "Proxy")
  }

  func testRuleExplanationBuilderUsesConnectionSourceAndPortInputs() throws {
    let builder = RuleExplanationBuilder()
    let connection = ConnectionSnapshot(
      id: "ports",
      network: "tcp",
      host: "api.example.com",
      sourceIP: "192.168.1.44",
      sourcePort: 50_010,
      destinationIP: "93.184.216.34",
      destinationPort: 443,
      inboundPort: 7890,
      processName: "Safari",
      upload: 0,
      download: 0,
      chain: ["Proxy"],
      rule: "DST-PORT",
      rulePayload: "443"
    )

    let destinationPort = builder.explanation(
      for: connection,
      rules: [
        RuntimeRule(index: 1, type: "DST-PORT", payload: "443", policy: "Proxy"),
        RuntimeRule(index: 2, type: "MATCH", payload: "", policy: "Fallback"),
      ]
    )
    let sourcePort = builder.explanation(
      for: connection,
      rules: [
        RuntimeRule(index: 1, type: "SRC-PORT", payload: "50000-50100", policy: "DIRECT"),
        RuntimeRule(index: 2, type: "MATCH", payload: "", policy: "Fallback"),
      ]
    )
    let inboundPort = builder.explanation(
      for: connection,
      rules: [
        RuntimeRule(index: 1, type: "IN-PORT", payload: "7890", policy: "Proxy"),
        RuntimeRule(index: 2, type: "MATCH", payload: "", policy: "Fallback"),
      ]
    )
    let sourceIP = builder.explanation(
      for: connection,
      rules: [
        RuntimeRule(index: 1, type: "SRC-IP-CIDR", payload: "192.168.1.0/24", policy: "DIRECT"),
        RuntimeRule(index: 2, type: "MATCH", payload: "", policy: "Fallback"),
      ]
    )

    guard case let .matched(destinationPortRule) = destinationPort.localOutcome else {
      return XCTFail("Expected destination port rule match")
    }
    guard case let .matched(sourcePortRule) = sourcePort.localOutcome else {
      return XCTFail("Expected source port rule match")
    }
    guard case let .matched(inboundPortRule) = inboundPort.localOutcome else {
      return XCTFail("Expected inbound port rule match")
    }
    guard case let .matched(sourceIPRule) = sourceIP.localOutcome else {
      return XCTFail("Expected source IP rule match")
    }

    XCTAssertEqual(destinationPortRule.type, "DST-PORT")
    XCTAssertEqual(sourcePortRule.type, "SRC-PORT")
    XCTAssertEqual(inboundPortRule.type, "IN-PORT")
    XCTAssertEqual(sourceIPRule.type, "SRC-IP-CIDR")
    XCTAssertEqual(destinationPort.simulationInput.destinationPort, "443")
    XCTAssertEqual(destinationPort.simulationInput.sourcePort, "50010")
    XCTAssertEqual(destinationPort.simulationInput.inboundPort, "7890")
    XCTAssertEqual(destinationPort.simulationInput.sourceIP, "192.168.1.44")
    XCTAssertEqual(destinationPort.simulationInput.process, "Safari")
  }

  /// Roadmap A1a. The simulator used to be fed `ConnectionSnapshot.host`, which the decoder had
  /// already backfilled with the destination IP. That made a sniffed connection look domainless and
  /// a domainless one look like it had been considered against every domain rule and rejected.
  func testRuleExplanationBuilderSimulatesTheRealDomainAndAddressSeparately() throws {
    let rules = [
      RuntimeRule(index: 1, type: "DOMAIN-SUFFIX", payload: "example.com", policy: "Proxy"),
      RuntimeRule(index: 2, type: "IP-CIDR", payload: "104.20.0.0/16", policy: "DIRECT"),
      RuntimeRule(index: 3, type: "MATCH", payload: "", policy: "Fallback"),
    ]
    let builder = RuleExplanationBuilder()

    // Sniffed with `override-destination: false`: `metadata.host` is empty, so this simulated the
    // domain rule against `104.20.23.154` and reported no match — while the core had matched the
    // sniffed name all along.
    let sniffed = builder.explanation(
      for: ConnectionSnapshot(
        id: "sniffed",
        network: "tcp",
        host: "",
        sniffHost: "api.example.com",
        destinationIP: "104.20.23.154",
        destinationPort: 443,
        upload: 0,
        download: 0,
        chain: ["Proxy"],
        rule: "DOMAIN-SUFFIX",
        rulePayload: "example.com"
      ),
      rules: rules
    )
    XCTAssertEqual(sniffed.simulationInput.destination, "api.example.com")
    guard case let .matched(sniffedRule) = sniffed.localOutcome else {
      return XCTFail("Expected the sniffed domain to match the domain rule")
    }
    XCTAssertEqual(sniffedRule.type, "DOMAIN-SUFFIX")

    // A named connection: the core leaves `destinationIP` empty, so before A1a an IP rule had no
    // address to simulate against at all. `remoteDestination` supplies it.
    let named = builder.explanation(
      for: ConnectionSnapshot(
        id: "named",
        network: "tcp",
        host: "cdn.example.net",
        destinationIP: "",
        remoteDestinationIP: "104.20.23.154",
        destinationPort: 443,
        upload: 0,
        download: 0,
        chain: ["DIRECT"],
        rule: "IP-CIDR",
        rulePayload: "104.20.0.0/16"
      ),
      rules: rules
    )
    XCTAssertEqual(named.simulationInput.destination, "104.20.23.154")
    guard case let .matched(namedRule) = named.localOutcome else {
      return XCTFail("Expected the remote destination to match the IP rule")
    }
    XCTAssertEqual(namedRule.type, "IP-CIDR")

    // No domain anywhere: the address is the only target there is, and the domain rule is not
    // reachable for this connection — which is the fact roadmap A1c reports to the user.
    let domainless = builder.explanation(
      for: ConnectionSnapshot(
        id: "domainless",
        network: "tcp",
        host: "",
        remoteDestinationIP: "203.0.113.9",
        destinationPort: 443,
        upload: 0,
        download: 0,
        chain: ["Fallback"],
        rule: "MATCH"
      ),
      rules: rules
    )
    XCTAssertEqual(domainless.simulationInput.destination, "203.0.113.9")
    XCTAssertEqual(domainless.target, "203.0.113.9")
  }

  func testPreviewGroupsExtractXboardStyleInlineYaml() throws {
    let source = """
    mixed-port: 7890
    proxies:
        - { name: '[Hy2]HK Hysteria', server: example.com, port: 23006, skip-cert-verify: true, type: hysteria2, password: password }
        - { name: '[vless]JP Nano', type: vless, server: example.net, port: 443, uuid: 00000000-0000-0000-0000-000000000000, tls: true }
    proxy-groups:
        - { name: Elite, type: select, proxies: [自动选择, '[Hy2]HK Hysteria', '[vless]JP Nano'] }
        - { name: 自动选择, type: url-test, proxies: ['[Hy2]HK Hysteria', '[vless]JP Nano'], url: 'http://www.gstatic.com/generate_204', interval: 86400 }
    rules:
        - MATCH,Elite
    """

    let groups = try ProfilePreviewBuilder().groups(from: source, profileName: "Elite")

    XCTAssertEqual(groups.map(\.name), ["Elite", "自动选择"])
    XCTAssertEqual(groups.first?.nodes.map(\.name), ["自动选择", "[Hy2]HK Hysteria", "[vless]JP Nano"])
    XCTAssertEqual(groups.first?.nodes.map(\.type), ["url-test", "hysteria2", "vless"])
    XCTAssertNil(groups.first?.nodes[0].serverHost)
    XCTAssertEqual(groups.first?.nodes[1].serverHost, "example.com")
    XCTAssertEqual(groups.first?.nodes[1].serverPort, 23006)
    XCTAssertEqual(groups.first?.nodes[2].serverHost, "example.net")
    XCTAssertEqual(groups.first?.nodes[2].serverPort, 443)
  }

  func testPreviewGroupsExpandInlineProviderPayloads() throws {
    let source = """
    proxy-providers:
      Remote:
        type: file
        path: ./remote.yaml
        payload:
          - { name: Provider Node A, type: hysteria2, server: a.example, port: 443, udp: true, tfo: "true" }
          - { name: Provider Node B, type: vless, server: b.example, port: 8443, xudp: true }
    proxy-groups:
      - name: Main
        type: select
        use: [Remote]
    rules:
      - MATCH,Main
    """

    let groups = try ProfilePreviewBuilder().groups(from: source, profileName: "Remote")

    XCTAssertEqual(groups.map(\.name), ["Main"])
    XCTAssertEqual(groups.first?.nodes.map(\.name), ["Provider Node A", "Provider Node B"])
    XCTAssertEqual(groups.first?.nodes.map(\.providerName), ["Remote", "Remote"])
    XCTAssertEqual(groups.first?.nodes.first?.type, "hysteria2")
    XCTAssertEqual(groups.first?.nodes.first?.serverHost, "a.example")
    XCTAssertEqual(groups.first?.nodes.first?.serverPort, 443)
    XCTAssertEqual(groups.first?.nodes.first?.udpSupported, true)
    XCTAssertEqual(groups.first?.nodes.first?.tfoSupported, true)
    XCTAssertEqual(groups.first?.nodes.last?.xudpSupported, true)
  }

  func testPreviewGroupsLabelMihomoBuiltInProxyPolicies() throws {
    let source = """
    proxy-groups:
      - name: Main
        type: select
        proxies: [PASS, PASS-RULE, COMPATIBLE, REJECT-DROP, DIRECT]
    rules:
      - MATCH,Main
    """

    let groups = try ProfilePreviewBuilder().groups(from: source, profileName: "Built-ins")
    let nodes = try XCTUnwrap(groups.first?.nodes)

    XCTAssertEqual(nodes.map(\.name), ["PASS", "PASS-RULE", "COMPATIBLE", "REJECT-DROP", "DIRECT"])
    XCTAssertEqual(nodes.map(\.type), ["pass", "pass-rule", "compatible", "reject", "direct"])
    XCTAssertTrue(nodes.allSatisfy(\.isSelectable))
    XCTAssertEqual(nodes.map(\.supportsDelayTesting), [false, false, true, false, true])
  }

  func testDelayTestingSupportExcludesOnlyTheUnprobeableBuiltInOutbounds() throws {
    // Verified against the bundled core (v1.19.29): these four answer /proxies/<name>/delay with
    // HTTP 503 no matter what, so probing them can only ever record a phantom failure.
    for name in ["REJECT", "REJECT-DROP", "PASS", "PASS-RULE"] {
      XCTAssertFalse(
        MihomoBuiltInProxy.supportsDelayTesting(name: name, type: "Selector"),
        "\(name) must be excluded from delay testing"
      )
      XCTAssertFalse(
        MihomoBuiltInProxy.supportsDelayTesting(name: name.lowercased(), type: ""),
        "\(name) must be excluded case-insensitively"
      )
    }

    // The same outbounds keyed by type, both as the runtime reports them and as the profile
    // preview synthesizes them.
    for type in ["Reject", "RejectDrop", "Pass", "PassRule", "reject", "reject-drop", "pass-rule"] {
      XCTAssertFalse(
        MihomoBuiltInProxy.supportsDelayTesting(name: "Renamed", type: type),
        "type \(type) must be excluded from delay testing"
      )
    }

    // DIRECT, COMPATIBLE and GLOBAL all return a real measurement, so they stay testable.
    XCTAssertTrue(MihomoBuiltInProxy.supportsDelayTesting(name: "DIRECT", type: "Direct"))
    XCTAssertTrue(MihomoBuiltInProxy.supportsDelayTesting(name: "COMPATIBLE", type: "Compatible"))
    XCTAssertTrue(MihomoBuiltInProxy.supportsDelayTesting(name: "GLOBAL", type: "Selector"))
    XCTAssertTrue(MihomoBuiltInProxy.supportsDelayTesting(name: "Japan", type: "vless"))
    // A user node whose name merely contains a reserved word is still testable.
    XCTAssertTrue(MihomoBuiltInProxy.supportsDelayTesting(name: "REJECT-ish Relay", type: "ss"))
  }

  func testPreviewGroupsExtractBase64URIProviderContent() throws {
    let source = """
    vless://00000000-0000-0000-0000-000000000000@example.com:443?security=tls&sni=example.com#VLESS%20Node
    hysteria2://password@example.net:8443?sni=example.net&insecure=1#Hysteria2%20Node
    """
    let encoded = Data(source.utf8).base64EncodedString()

    let groups = try ProfilePreviewBuilder().groups(from: encoded, profileName: "Xboard")

    XCTAssertEqual(groups.map(\.name), ["Proxy", "Auto"])
    XCTAssertEqual(groups.first?.nodes.map(\.name), ["Auto", "VLESS Node", "Hysteria2 Node", "DIRECT"])
    XCTAssertEqual(groups.first?.nodes.map(\.type), ["url-test", "vless", "hysteria2", "direct"])
    XCTAssertEqual(groups.first?.nodes[1].serverHost, "example.com")
    XCTAssertEqual(groups.first?.nodes[1].serverPort, 443)
    XCTAssertEqual(groups.first?.nodes[2].serverHost, "example.net")
    XCTAssertEqual(groups.first?.nodes[2].serverPort, 8443)
  }

  private var outboundBaseConfig: String {
    """
    proxies:
      - name: Node
        type: ss
        server: node.example
        port: 443
        cipher: aes-128-gcm
        password: profile-secret
    proxy-groups:
      - name: Proxy
        type: select
        proxies: [Node, DIRECT]
    rules:
      - MATCH,Proxy
    """
  }

  private func outboundEndpoint(
    id: String,
    kind: OutboundProxyEndpointKind,
    host: String,
    port: Int,
    username: String? = nil,
    password: String? = nil,
    udpEnabled: Bool = false
  ) -> ResolvedOutboundProxyEndpoint {
    ResolvedOutboundProxyEndpoint(
      endpoint: OutboundProxyEndpoint(
        id: UUID(uuidString: id)!,
        name: "Test Outbound",
        kind: kind,
        host: host,
        port: port,
        authentication: username.map(OutboundProxyAuthentication.init(username:)),
        socks5Options: OutboundProxySOCKS5Options(udpEnabled: udpEnabled)
      ),
      password: password
    )
  }

  private func posixPermissions(at url: URL) throws -> Int {
    let value = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
    return value.intValue & 0o777
  }

  private func providerContentPath(in runtimeConfigURL: URL) throws -> String {
    let output = try String(contentsOf: runtimeConfigURL, encoding: .utf8)
    let yaml = try XCTUnwrap(Yams.load(yaml: output) as? [String: Any])
    let providers = try XCTUnwrap(yaml["proxy-providers"] as? [String: Any])
    let provider = try XCTUnwrap(providers["clashmax-subscription-provider"] as? [String: Any])
    return try XCTUnwrap(provider["path"] as? String)
  }

  private func setModificationDate(_ date: Date, for urls: [URL]) throws {
    for url in urls {
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
  }
}
