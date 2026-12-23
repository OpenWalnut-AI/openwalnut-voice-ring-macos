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

  private var ring: Ring?
  private var existingClips: Set<String> = []
  private var closing = false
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
    if busy {
      await withCheckedContinuation { readyToClose = $0 }
    }
    if let ring { await ring.close() }
    ring = nil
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
