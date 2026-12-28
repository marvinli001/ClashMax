@testable import ClashMax
import Foundation
import XCTest

@MainActor
func XCTAssertThrowsErrorAsync<T>(
  _ expression: () async throws -> T,
  _ message: @autoclosure () -> String = "",
  file: StaticString = #filePath,
  line: UInt = #line
) async {
  do {
    _ = try await expression()
    XCTFail(message(), file: file, line: line)
  } catch {}
}

@MainActor
func XCTAssertThrowsErrorAsync<T>(
  _ expression: () async throws -> T,
  _ message: @autoclosure () -> String = "",
  file: StaticString = #filePath,
  line: UInt = #line,
  handler: (Error) -> Void
) async {
  do {
    _ = try await expression()
    XCTFail(message(), file: file, line: line)
  } catch {
    handler(error)
  }
}

@MainActor
func XCTAssertThrowsCancellationErrorAsync<T>(
  _ expression: () async throws -> T,
  _ message: @autoclosure () -> String = "",
  file: StaticString = #filePath,
  line: UInt = #line
) async {
  do {
    _ = try await expression()
    XCTFail(message(), file: file, line: line)
  } catch is CancellationError {
  } catch {
    XCTFail("Expected CancellationError, got \(error)", file: file, line: line)
  }
}

final class URLProtocolRecorder: @unchecked Sendable {
  private nonisolated(unsafe) static var active: URLProtocolRecorder?
  private let lock = NSLock()
  private var recordedRequest: URLRequest?
  private var recordedRequests: [URLRequest] = []
  private var recordedBody: Data?
  private let responseBody: String
  private let responseHeaders: [String: String]
  private let responseDelay: TimeInterval
  private let statusCodes: [Int]
  private var responseIndex = 0

  init(
    responseBody: String = #"{"delay":42}"#,
    responseHeaders: [String: String] = ["Content-Type": "application/json"],
    responseDelay: TimeInterval = 0,
    statusCode: Int = 200,
    statusCodes: [Int]? = nil
  ) {
    self.responseBody = responseBody
    self.responseHeaders = responseHeaders
    self.responseDelay = responseDelay
    self.statusCodes = statusCodes?.isEmpty == false ? statusCodes! : [statusCode]
  }

  var configuration: URLSessionConfiguration {
    Self.active = self
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RecordingURLProtocol.self]
    return configuration
  }

  static func configurationReturning(_ body: String) -> URLSessionConfiguration {
    let recorder = URLProtocolRecorder(responseBody: body)
    return recorder.configuration
  }

  var lastRequest: URLRequest? {
    lock.lock()
    defer { lock.unlock() }
    return recordedRequest
  }

  var requests: [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recordedRequests
  }

  var lastBody: Data? {
    lock.lock()
    defer { lock.unlock() }
    return recordedBody
  }

  fileprivate func record(_ request: URLRequest, body: Data?) {
    lock.lock()
    recordedRequest = request
    recordedRequests.append(request)
    recordedBody = body
    lock.unlock()
  }

  fileprivate static func current() -> URLProtocolRecorder? {
    active
  }

  fileprivate func responseData() -> Data {
    responseBody.data(using: .utf8)!
  }

  fileprivate func headerFields() -> [String: String] {
    responseHeaders
  }

  fileprivate func responseStatusCode() -> Int {
    lock.lock()
    defer { lock.unlock() }
    let index = min(responseIndex, statusCodes.count - 1)
    responseIndex += 1
    return statusCodes[index]
  }

  fileprivate func delayResponseIfNeeded() {
    if responseDelay > 0 {
      Thread.sleep(forTimeInterval: responseDelay)
    }
  }
}

final class RecordingURLProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let request = request
    let body = request.httpBody ?? Self.readBodyStream(request.httpBodyStream)

    URLProtocolRecorder.current()?.record(request, body: body)
    URLProtocolRecorder.current()?.delayResponseIfNeeded()
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: URLProtocolRecorder.current()?.responseStatusCode() ?? 200,
      httpVersion: nil,
      headerFields: URLProtocolRecorder.current()?.headerFields()
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: URLProtocolRecorder.current()?.responseData() ?? Data())
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func readBodyStream(_ stream: InputStream?) -> Data? {
    guard let stream else { return nil }
    stream.open()
    defer { stream.close() }

    var data = Data()
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
    defer { buffer.deallocate() }

    while stream.hasBytesAvailable {
      let count = stream.read(buffer, maxLength: 4096)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }

    return data
  }
}

@MainActor
final class FakeProcessLauncher: CoreProcessLaunching {
  let process = FakeRunningProcess()
  private(set) var lastArguments: [String] = []

  func launch(executable: URL, arguments: [String], environment: [String: String], workDirectory: URL) throws -> RunningCoreProcess {
    lastArguments = arguments
    return process
  }
}

@MainActor
final class FakeRunningProcess: RunningCoreProcess {
  let processIdentifier: Int32
  var onTermination: ((Int32) -> Void)?
  private(set) var didTerminate = false
  private(set) var didKill = false
  private(set) var isRunning = true
  var stubbedOutputTail = ""

  init(processIdentifier: Int32 = 42) {
    self.processIdentifier = processIdentifier
  }

  func terminate() {
    didTerminate = true
    isRunning = false
  }

  func kill() {
    didKill = true
    isRunning = false
  }

  func finish(exitCode: Int32) {
    isRunning = false
    onTermination?(exitCode)
  }

  /// Honors `maxBytes` like the real drain does, so a test can put a diagnostic line out of reach
  /// of the short "Core output" excerpt but inside the wider scan window.
  func recentOutputTail(maxBytes: Int) -> String {
    guard stubbedOutputTail.utf8.count > maxBytes else { return stubbedOutputTail }
    return String(decoding: stubbedOutputTail.utf8.suffix(maxBytes), as: UTF8.self)
  }
}

final class RecordingCommandRunner: CommandRunning, @unchecked Sendable {
  let outputs: [String: String]
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.RecordingCommandRunner")
  private var _commands: [String] = []
  private var _displayCommands: [String] = []

  init(outputs: [String: String]) {
    self.outputs = outputs
  }

  /// The real executable and arguments, secrets included.
  var commands: [String] {
    queue.sync { _commands }
  }

  /// What a human would have been shown for each command.
  var displayCommands: [String] {
    queue.sync { _displayCommands }
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    queue.sync {
      _commands.append(command)
    }
    return outputs[command] ?? ""
  }

  func run(_ invocation: CommandInvocation) async throws -> String {
    queue.sync {
      _displayCommands.append(invocation.displayDescription)
    }
    return try await run(invocation.executable, invocation.arguments)
  }
}

final class SequencedRecordingCommandRunner: CommandRunning, @unchecked Sendable {
  private let queue = DispatchQueue(label: "io.github.clashmax.tests.SequencedRecordingCommandRunner")
  private var outputs: [String: [String]]
  private var _commands: [String] = []

  init(outputs: [String: [String]]) {
    self.outputs = outputs
  }

  var commands: [String] {
    queue.sync { _commands }
  }

  func run(_ executable: String, _ arguments: [String]) async throws -> String {
    let command = ([executable] + arguments).joined(separator: " ")
    return queue.sync {
      _commands.append(command)
      guard var values = outputs[command], !values.isEmpty else {
        return ""
      }
      let value = values.removeFirst()
      outputs[command] = values
      return value
    }
  }
}

@MainActor
final class StaticSystemExtensionRequester: SystemExtensionRequesting {
  var activationState: NetworkExtensionInstallState
  var snapshots: [SystemExtensionSnapshot]
  private(set) var activatedIdentifiers: [String] = []
  private(set) var propertyIdentifiers: [String] = []

  init(
    activationState: NetworkExtensionInstallState = .activated,
    snapshots: [SystemExtensionSnapshot] = []
  ) {
    self.activationState = activationState
    self.snapshots = snapshots
  }

  func activate(identifier: String) async -> NetworkExtensionInstallState {
    activatedIdentifiers.append(identifier)
    return activationState
  }

  func properties(identifier: String) async -> [SystemExtensionSnapshot] {
    propertyIdentifiers.append(identifier)
    return snapshots
  }
}

final class RecordingLaunchServicesRegistrar: LaunchServicesRegistering {
  var error: Error?
  var onRegister: (() -> Void)?
  private(set) var registerCallCount = 0

  func registerCurrentApplicationIfNeeded() async throws {
    registerCallCount += 1
    onRegister?()
    if let error {
      throw error
    }
  }
}

@MainActor
final class RecordingTransparentProxyManager: TransparentProxyManaging {
  var currentStatus: NetworkExtensionTunnelStatus
  var startStatus: NetworkExtensionTunnelStatus
  var stopStatus: NetworkExtensionTunnelStatus
  var startError: Error?
  var stopError: Error?
  var lastDisconnectErrorMessage: String?
  var onStart: (() -> Void)?
  var onStop: (() -> Void)?
  private(set) var setupPermissions: [Bool] = []
  private(set) var startConfigurations: [NetworkExtensionRuntimeConfiguration] = []
  private(set) var statusIdentifiers: [String] = []
  private(set) var stopIdentifiers: [String] = []
  private(set) var legacyCleanupIdentifiers: [String] = []

  init(
    currentStatus: NetworkExtensionTunnelStatus = .disconnected,
    startStatus: NetworkExtensionTunnelStatus = .connected,
    stopStatus: NetworkExtensionTunnelStatus = .disconnected
  ) {
    self.currentStatus = currentStatus
    self.startStatus = startStatus
    self.stopStatus = stopStatus
  }

  func status(forProviderBundleIdentifier identifier: String) async throws -> NetworkExtensionTunnelStatus {
    statusIdentifiers.append(identifier)
    return currentStatus
  }

  func removeLegacyPacketTunnelConfiguration(providerBundleIdentifier identifier: String) async throws {
    legacyCleanupIdentifiers.append(identifier)
  }

  func startProxy(configuration: NetworkExtensionRuntimeConfiguration, allowSetup: Bool) async throws -> NetworkExtensionTunnelStatus {
    setupPermissions.append(allowSetup)
    startConfigurations.append(configuration)
    onStart?()
    if let startError {
      throw startError
    }
    currentStatus = startStatus
    return startStatus
  }

  func stopProxy(providerBundleIdentifier identifier: String) async throws -> NetworkExtensionTunnelStatus {
    stopIdentifiers.append(identifier)
    onStop?()
    if let stopError {
      throw stopError
    }
    currentStatus = stopStatus
    return stopStatus
  }

  func lastDisconnectError(forProviderBundleIdentifier identifier: String) async -> String? {
    lastDisconnectErrorMessage
  }
}
