import CoreBluetooth
import Foundation
import SwiftUI
import VoiceRing

@MainActor
final class RingModel: ObservableObject {
  struct Device: Identifiable {
    let id: String
    let name: String
    let rssi: Int
  }

  struct Clip: Identifiable {
    let id: String
    let recordedAt: Date?
    let duration: TimeInterval?
  }

  enum Reading: String {
    case heartRate, spo2, temperature

    var label: (String, String) {
      switch self {
      case .heartRate: return ("Heart rate", "心率")
      case .spo2: return ("Blood oxygen", "血氧")
      case .temperature: return ("Temperature", "温度")
      }
    }
  }

  @Published var language = UserDefaults.standard.string(forKey: "demo-language") ?? "en" {
    didSet { UserDefaults.standard.set(language, forKey: "demo-language") }
  }
  @Published private(set) var devices: [Device] = []
  @Published private(set) var clips: [Clip] = []
  @Published private(set) var state: Ring.Object = [:]
  @Published private(set) var scanning = false
  @Published private(set) var busy = false
  @Published private(set) var measurements: Ring.Object = [:]
  @Published private(set) var reading: Reading?
  @Published private(set) var historyCount: Int?
  @Published private(set) var touchCode: Int?
  @Published private(set) var message = ""
  @Published private(set) var failure: String?
  @Published private(set) var checks: [RingCheck] = []
  @Published private(set) var checking = false
  @Published private(set) var stoppingChecks = false
  @Published private(set) var checkReport: RingCheckReport?

  private var ring: Ring?
  private var existingClips: Set<String> = []
  private var closing = false
  private var testReading: Reading?
  private var finalMeasurement: Ring.Object?
  private var testHistory: [Ring.Object] = []
  private var readyToClose: CheckedContinuation<Void, Never>?

  var isReady: Bool { ring != nil }
  var connected: Bool { state["connected"] as? Bool == true }
  var recording: Bool { state["recording"] as? Bool == true }
  var touching: Bool { state["touchMonitoring"] as? Bool == true }
  var canReconnect: Bool { state["savedId"] is String }
  var playing: String? { state["playing"] as? String }

  func text(_ english: String, _ chinese: String) -> String {
    language == "zh-Hans" ? chinese : english
  }

  func setup() async {
    guard ring == nil, !busy, !closing else { return }
    busy = true
    defer { finishedAction() }
    do {
      let session = try await Ring.open(account: "macos-native-demo")
      ring = session
      session.onEvent = { [weak self] event in self?.receive(event) }
      acceptState(try await session.call("state"))
      try await loadClips(session)
    } catch {
      failure = error.localizedDescription
    }
  }

  func scan() {
    guard !scanning, !connected else { return }
    run { session in
      self.devices = []
      self.scanning = true
      do {
        try await self.prepareBluetooth(session)
        try await session.call("scan")
        self.message = self.text("Scanning for nearby rings…", "正在扫描附近的戒指…")
      } catch {
        self.scanning = false
        throw error
      }
    }
  }

  func stopScan() { command("stopScan") }

  func connect(_ device: Device?) {
    guard !connected else { return }
    run { session in
      try await self.prepareBluetooth(session)
      if let device {
        self.acceptState(try await session.call("connect", ["id": device.id]))
      } else {
        self.acceptState(try await session.call("reconnect"))
      }
      self.scanning = false
      self.message = self.text("Ring connected.", "戒指已连接。")
    }
  }

  func command(_ operation: String) {
    run { session in
      self.acceptState(try await session.call(operation))
    }
  }

  func syncHistory() {
    run { session in
      let samples = try await session.call("syncHistory") as? [Ring.Object] ?? []
      self.historyCount = samples.count
      self.message = self.text("History sync complete.", "历史同步完成。")
    }
  }

  func startMeasurement(_ kind: Reading) {
    run { session in
      self.measurements = [:]
      self.reading = kind
      do {
        try await session.call("measure", ["kind": kind.rawValue, "seconds": 30])
      } catch {
        self.reading = nil
        throw error
      }
    }
  }

  func stopMeasurement() {
    run { session in
      try await session.call("stopMeasurement")
      self.reading = nil
    }
  }

  func startRecording() {
    run { session in
      try await self.loadClips(session)
      self.existingClips = Set(self.clips.map(\.id))
      self.acceptState(try await session.call("startVoiceRecording", ["consent": true]))
    }
  }

  func stopRecording() {
    run { session in
      self.acceptState(try await session.call("stopVoiceRecording"))
      try await self.loadClips(session)
      if let clip = self.clips.first(where: { !self.existingClips.contains($0.id) }) {
        self.message = self.text("Recording saved.", "录音已保存。")
        self.acceptState(try await session.call("togglePlayback", ["id": clip.id]))
      } else {
        self.message = self.text("The ring did not return a new recording.", "戒指没有返回新的录音。")
      }
    }
  }

  func play(_ clip: Clip) {
    run { session in
      self.acceptState(try await session.call("togglePlayback", ["id": clip.id]))
    }
  }

  func close() async {
    closing = true
    stopChecks()
    if busy {
      await withCheckedContinuation { readyToClose = $0 }
    }
    if let ring { await ring.close() }
    ring = nil
  }

  func runChecks(includeMeasurements: Bool) {
    guard !scanning, !recording, !touching, reading == nil else { return }
    run { session in
      await self.executeChecks(session, includeMeasurements: includeMeasurements)
    }
  }

  func stopChecks() {
    if checking { stoppingChecks = true }
  }

  func reportData() -> Data? {
    guard let checkReport else { return nil }
    do {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      return try encoder.encode(checkReport)
    } catch {
      reportExportFailed(error)
      return nil
    }
  }

  func reportSaved() {
    failure = nil
    message = text("Test report saved.", "测试报告已保存。")
  }

  func reportExportFailed(_ error: Error) {
    failure = error.localizedDescription
  }

  private func executeChecks(_ session: Ring, includeMeasurements: Bool) async {
    let startedAt = Date()
    checks = RingCheck.Kind.allCases.map(RingCheck.init)
    checkReport = nil
    testHistory = []
    checking = true
    stoppingChecks = false
    var blocked = false
    var measurementStopFailed = false
    var recoveriesRemaining = 4
    let deferred: [RingCheck.Kind] = [.history, .sleep, .clips]
    let measurements: [RingCheck.Kind] = [.heartRate, .temperature, .spo2]
    let order =
      includeMeasurements
      ? RingCheck.Kind.allCases.filter { $0.reading == nil && !deferred.contains($0) }
        + measurements + deferred
      : RingCheck.Kind.allCases
    defer {
      checkReport = RingCheckReport(
        startedAt: startedAt, endedAt: Date(), rows: checks.map(\.result))
      checking = false
      stoppingChecks = false
      testReading = nil
      finalMeasurement = nil
      testHistory = []
    }

    for kind in order {
      guard let index = checks.firstIndex(where: { $0.id == kind }) else { continue }
      if stoppingChecks {
        skipCheck(index, because: .cancelled)
        continue
      }
      if !includeMeasurements && kind.reading != nil {
        skipCheck(index, because: .notSelected)
        continue
      }
      if (blocked && kind != .clips)
        || (measurementStopFailed
          && (kind.reading != nil || deferred.contains(kind) && kind != .clips))
      {
        skipCheck(index, because: measurementStopFailed ? .stopFailed : .dependency)
        continue
      }

      checks[index].result.status = .running
      let start = ProcessInfo.processInfo.systemUptime
      do {
        let detail: String?
        do {
          detail = try await check(kind, on: session)
        } catch  where canRecoverCheck(error, kind: kind, budget: recoveriesRemaining) {
          recoveriesRemaining -= 1
          checks[index].detail = text("Ring disconnected. Reconnecting…", "戒指已断开，正在重连…")
          do {
            try await restoreCheckConnection(session)
          } catch {
            if stoppingChecks { throw CheckError.cancelled }
            throw CheckError.disconnected
          }
          if let reading = kind.reading {
            do { try await session.call("stopMeasurement") } catch { throw CheckError.stopFailed }
            // Use the SDK's short heart-rate cycle after a transport timeout.
            detail = try await checkMeasurement(
              reading, on: session, shortRetry: reading == .heartRate)
          } else {
            detail = try await check(kind, on: session)
          }
        }
        if stoppingChecks { throw CheckError.cancelled }
        checks[index].detail = detail
        checks[index].result.status = .passed
      } catch  where stoppingChecks && (error as? CheckError) != .stopFailed {
        skipCheck(index, because: .cancelled)
      } catch let issue as CheckError where [.noData, .noSleepSamples].contains(issue) {
        checks[index].result.status = .noData
        checks[index].result.reason = issue.rawValue
        checks[index].detail = text(issue.label.0, issue.label.1)
      } catch let issue as CheckError where [.selectDevice, .cancelled, .charging].contains(issue) {
        skipCheck(index, because: issue)
      } catch {
        let issue = error as? CheckError
        checks[index].result.status = .failed
        checks[index].result.reason = issue?.rawValue ?? "sdkError"
        checks[index].detail =
          issue.map { text($0.label.0, $0.label.1) } ?? error.localizedDescription
        if issue == .stopFailed { measurementStopFailed = true }
      }
      checks[index].result.durationMs = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      if [.initialization, .bluetooth, .connection, .battery].contains(kind)
        && checks[index].result.status != .passed
      {
        blocked = true
      }
    }
    message = stoppingChecks ? text("Test stopped.", "测试已停止。") : text("Test finished.", "测试已完成。")
  }

  private func canRecoverCheck(_ error: Error, kind: RingCheck.Kind, budget: Int) -> Bool {
    !stoppingChecks && budget > 0 && canReconnect
      && ![.initialization, .bluetooth, .connection].contains(kind)
      && (error as? CheckError) != .stopFailed
      && ((error as? CheckError) == .disconnected || !connected)
  }

  private func restoreCheckConnection(_ session: Ring) async throws {
    try await Task.sleep(nanoseconds: 750_000_000)
    guard !stoppingChecks else { throw CheckError.cancelled }
    try await prepareBluetooth(session)
    guard !stoppingChecks else { throw CheckError.cancelled }
    acceptState(try await session.call("reconnect"))
    guard connected else { throw CheckError.disconnected }
    guard !stoppingChecks else { throw CheckError.cancelled }
  }

  private func skipCheck(_ index: Int, because issue: CheckError) {
    checks[index].result.status = .skipped
    checks[index].result.reason = issue.rawValue
    checks[index].detail = text(issue.label.0, issue.label.1)
  }

  private func check(_ kind: RingCheck.Kind, on session: Ring) async throws -> String? {
    if let reading = kind.reading { return try await checkMeasurement(reading, on: session) }

    switch kind {
    case .initialization:
      guard let snapshot = try await session.call("state") as? Ring.Object,
        snapshot["connected"] is Bool
      else { throw CheckError.invalidResponse }
      acceptState(snapshot)
    case .bluetooth:
      try await prepareBluetooth(session)
    case .connection:
      guard connected || canReconnect else { throw CheckError.selectDevice }
      if !connected { acceptState(try await session.call("reconnect")) }
      guard connected else { throw CheckError.disconnected }
    case .battery:
      acceptState(try await session.call("refresh"))
      guard connected else { throw CheckError.disconnected }
      guard let battery = state["battery"] as? Int, (0...102).contains(battery)
      else { throw CheckError.invalidResponse }
      if battery == 101 { return text("Charging", "充电中") }
      if battery == 102 { return text("Charged", "已充满") }
      return "\(battery)%"
    case .firmware:
      guard connected else { throw CheckError.disconnected }
      guard let firmware = state["firmware"] as? String, !firmware.isEmpty
      else { throw CheckError.noData }
      return firmware
    case .steps:
      guard connected else { throw CheckError.disconnected }
      guard let steps = state["steps"] as? Int else { throw CheckError.noData }
      guard steps >= 0 else { throw CheckError.invalidResponse }
      return text("\(steps) steps", "\(steps) 步")
    case .details:
      guard connected else { throw CheckError.disconnected }
      acceptState(try await session.call("details"))
      guard let details = state["details"] as? Ring.Object else { throw CheckError.noData }
      let name = details["name"] as? String ?? "OpenWalnut Voice Ring"
      if let interval = details["interval"] as? Int {
        return name + " · "
          + (interval == 0
            ? text("Auto-measurement off", "定时测量关闭")
            : text("Every \(interval) s", "每 \(interval) 秒"))
      }
      return name
    case .history:
      guard connected else { throw CheckError.disconnected }
      guard let rows = try await session.call("syncHistory") as? [Ring.Object],
        rows.allSatisfy({ ($0["timestamp"] as? Double ?? 0) > 0 })
      else { throw CheckError.invalidResponse }
      testHistory = rows
      historyCount = rows.count
      guard !rows.isEmpty else { throw CheckError.noData }
      return text("\(rows.count) samples", "\(rows.count) 条记录")
    case .sleep:
      guard connected else { throw CheckError.disconnected }
      let cutoff = Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970
      let cachedSamples = testHistory.filter {
        ($0["timestamp"] as? Double ?? 0) >= cutoff && $0["sleep_mode"] is Int
      }
      if !cachedSamples.isEmpty {
        return text("\(cachedSamples.count) sampled points", "\(cachedSamples.count) 个采样点")
      }
      if let battery = state["battery"] as? Int, battery == 101 || battery == 102 {
        throw CheckError.charging
      }
      let since = Int64(cutoff * 1000)
      guard let rows = try await session.call("sleep", ["since": since]) as? [Ring.Object],
        rows.allSatisfy({ $0["at"] is Double && $0["asleep"] is Bool })
      else { throw CheckError.invalidResponse }
      guard !rows.isEmpty else { throw CheckError.noSleepSamples }
      return text("\(rows.count) sampled points", "\(rows.count) 个采样点")
    case .clips:
      try await loadClips(session)
      return text("\(clips.count) clips", "\(clips.count) 条录音")
    case .spo2, .heartRate, .temperature:
      throw CheckError.invalidResponse
    }
    return nil
  }

  private func checkMeasurement(_ reading: Reading, on session: Ring, shortRetry: Bool = false)
    async throws -> String
  {
    for attempt in 0...6 {
      try await waitForCheck(attempt == 0 ? 2 : 5.5)
      let result = try await measure(
        reading, on: session, seconds: reading == .temperature || shortRetry ? 10 : 30)
      if let error = result["error"] as? String {
        let sensorBusy =
          result["worn"] as? String == "busy"
          || error.localizedCaseInsensitiveContains("ring is busy")
        if sensorBusy && attempt < 6 { continue }
        if sensorBusy { throw CheckError.sensorBusy }
        throw RingMeasurementError(message: error)
      }
      let field = reading == .spo2 ? "oxygen" : reading.rawValue
      guard let value = result[field] as? Double, value.isFinite, value > 0,
        reading != .spo2 || value <= 100
      else { throw CheckError.noReading }
      switch reading {
      case .spo2: return "\(value.formatted())%"
      case .heartRate: return "\(value.formatted()) bpm"
      case .temperature: return "\((value / 100).formatted()) °C"
      }
    }
    throw CheckError.sensorBusy
  }

  private func measure(_ reading: Reading, on session: Ring, seconds: Int) async throws
    -> Ring.Object
  {
    testReading = reading
    finalMeasurement = nil
    measurements = [:]
    defer { testReading = nil }
    let outcome: Result<Ring.Object, Error>
    do {
      try await session.call(
        "measure",
        [
          "kind": reading.rawValue, "seconds": seconds,
        ])
      let deadline = ProcessInfo.processInfo.systemUptime + 45
      while finalMeasurement == nil && ProcessInfo.processInfo.systemUptime < deadline {
        try await waitForCheck(0.2)
      }
      guard let result = finalMeasurement else { throw CheckError.noFinal }
      outcome = .success(result)
    } catch {
      outcome = .failure(error)
    }
    if connected {
      do { try await session.call("stopMeasurement") } catch { throw CheckError.stopFailed }
    } else {
      throw CheckError.disconnected
    }
    if stoppingChecks { throw CheckError.cancelled }
    return try outcome.get()
  }

  private func waitForCheck(_ seconds: TimeInterval) async throws {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
      if stoppingChecks { throw CheckError.cancelled }
      guard connected else { throw CheckError.disconnected }
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      if remaining <= 0 { return }
      try await Task.sleep(nanoseconds: UInt64(min(remaining, 0.2) * 1_000_000_000))
    } while true
  }

  private func prepareBluetooth(_ session: Ring) async throws {
    let awaitingPermission = CBManager.authorization == .notDetermined
    if awaitingPermission {
      message = text("Allow Bluetooth access in the macOS prompt.", "请在 macOS 提示中允许蓝牙访问。")
    }
    do {
      try await session.call("prepare", ["request": true])
    } catch {
      guard awaitingPermission else { throw bluetoothError(fallback: error) }
      // The SDK's radio timeout can elapse while the system prompt is still open.
      for _ in 0..<60 {
        guard !closing, CBManager.authorization == .notDetermined else { break }
        try await Task.sleep(nanoseconds: 250_000_000)
      }
      guard !closing else { throw CancellationError() }
      guard CBManager.authorization == .allowedAlways else {
        throw bluetoothError(fallback: error)
      }
      try await session.call("prepare", ["request": false])
    }
  }

  private func bluetoothError(fallback: Error) -> Error {
    switch CBManager.authorization {
    case .notDetermined:
      return DemoBluetoothError(
        message: text(
          "Allow Bluetooth access, then select Scan again.", "允许蓝牙访问后，再点一次「扫描」。"))
    case .denied, .restricted:
      return DemoBluetoothError(
        message: text(
          "Bluetooth access is blocked. Check System Settings → Privacy & Security → Bluetooth.",
          "蓝牙访问受限。请检查「系统设置 → 隐私与安全性 → 蓝牙」。"))
    default:
      return fallback
    }
  }

  private func loadClips(_ session: Ring) async throws {
    let rows = try await session.call("clips") as? [Ring.Object] ?? []
    clips = rows.compactMap { row in
      guard let id = row["id"] as? String else { return nil }
      return Clip(
        id: id,
        recordedAt: (row["at"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
        duration: (row["durationMs"] as? Double).map { $0 / 1000 }
      )
    }
  }

  private func run(_ action: @escaping (Ring) async throws -> Void) {
    guard let ring, !busy, !closing else { return }
    busy = true
    failure = nil
    message = ""
    Task {
      defer { finishedAction() }
      do {
        try await action(ring)
      } catch {
        failure = error.localizedDescription
      }
    }
  }

  private func finishedAction() {
    busy = false
    readyToClose?.resume()
    readyToClose = nil
  }

  private func acceptState(_ payload: Any) {
    guard let value = payload as? Ring.Object, value["connected"] is Bool else { return }
    state = value
    if !connected { reading = nil }
  }

  private func receive(_ event: Ring.Object) {
    guard let type = event["type"] as? String else { return }
    let value = event["value"]
    switch type {
    case "state":
      if let value { acceptState(value) }
    case "found":
      guard scanning, let item = value as? Ring.Object, let id = item["id"] as? String else {
        return
      }
      let name = item["name"] as? String ?? "OpenWalnut Voice Ring"
      let device = Device(
        id: id, name: name.isEmpty ? "OpenWalnut Voice Ring" : name, rssi: item["rssi"] as? Int ?? 0
      )
      if let index = devices.firstIndex(where: { $0.id == id }) {
        devices[index] = device
      } else {
        devices.append(device)
      }
    case "scanStopped":
      scanning = false
      if devices.isEmpty && failure == nil {
        message = text(
          "No rings found. Wake the ring and disconnect it from other apps.",
          "没有发现戒指。请唤醒戒指，并断开其他 App 的连接。")
      } else if failure == nil {
        message = text("Select a ring from the list.", "从列表中选择戒指。")
      }
    case "scanError":
      scanning = false
      failure = text(
        "Scan failed. Check Bluetooth access in System Settings.", "扫描失败。请在系统设置中检查蓝牙权限。")
    case "vitals":
      if let result = value as? Ring.Object {
        measurements = result
        if checking {
          let isFinal = result["completed"] as? Bool == true || result["error"] is String
          if isFinal && (result["kind"] as? String) == testReading?.rawValue {
            finalMeasurement = result
          }
          return
        }
        if let error = result["error"] as? String, !error.isEmpty {
          failure = error
          reading = nil
        } else if result["completed"] as? Bool == true {
          reading = nil
        }
      }
    case "touch":
      touchCode = value as? Int ?? (value as? Ring.Object)?["code"] as? Int
    default:
      break
    }
  }

}

private struct DemoBluetoothError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

private struct RingMeasurementError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}
