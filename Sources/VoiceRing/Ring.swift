import AVFoundation
import CoreBluetooth
import CryptoKit
import Foundation
import OSLog
import VoiceRingCore

public struct RingError: LocalizedError {
  public let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

@MainActor
public final class Ring: NSObject, @preconcurrency CBCentralManagerDelegate,
  @preconcurrency CBPeripheralDelegate, AVAudioPlayerDelegate
{
  public typealias Object = [String: Any]
  public var onEvent: ((Object) -> Void)?
  private let log = Logger(subsystem: "ai.walnut.voice-ring", category: "Bluetooth")
  private var context: UnsafeMutableRawPointer?
  private var timer: DispatchWorkItem?
  private var pending = [Int: CheckedContinuation<Any, Error>]()
  private var sequence = 0
  private var closing = false
  private let root: URL
  private let key: String
  private var directory: URL { root.appendingPathComponent("owvr_recordings/" + key) }
  private var settings: URL { root.appendingPathComponent(key + ".json") }
  private var values = [String: String]()
  private var player: AVAudioPlayer?
  private var manager: CBCentralManager?
  private var device: CBPeripheral?
  private var listeners = [String: Int]()
  private var discovery: Int?
  private var channels = [CBCharacteristic]()
  private var remaining = Set<ObjectIdentifier>()
  private var writes = [(Int, CBCharacteristic, Data, Bool)]()
  private var writing = false
  private var subscribed = false

  private init(_ account: String) throws {
    guard !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw RingError("Account required")
    }
    key = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    root = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("OpenWalnutVoiceRing")
    super.init()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: settings.path) {
      values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: settings))
    }
    context = owvr_open()
    if context == nil { throw RingError("Could not start voice ring core") }
  }

  public static func open(account: String) async throws -> Ring {
    let ring = try Ring(account)
    _ = try await ring.invoke(
      "open",
      [
        "owner": account, "key": ring.key, "root": ring.root.path, "values": ring.values,
        "android": false, "phone": "macOS", "life": "resumed",
      ])
    return ring
  }

  @discardableResult public func call(_ operation: String, _ options: Object = [:]) async throws
    -> Any
  {
    guard !closing, operation != "open", operation != "close" else {
      throw RingError("Session unavailable")
    }
    if operation == "recoverRecording" {
      guard options["consent"] as? Bool == true else { throw RingError("Consent required") }
      _ = try await invoke("readHid", [:])
      return try await invoke("resetHold", options)
    }
    return try await invoke(operation, options)
  }

  public func close() async {
    guard !closing else { return }
    closing = true
    _ = try? await invoke("close", [:])
    releaseSession()
  }

  private func invoke(_ op: String, _ args: Object) async throws -> Any {
    guard context != nil, JSONSerialization.isValidJSONObject(args) else {
      throw RingError("Closed session or invalid JSON")
    }
    sequence += 1
    return try await withCheckedThrowingContinuation { c in
      pending[sequence] = c
      pump(["call", sequence, op, args])
    }
  }
  deinit { if let context { owvr_drop(context) } }
  private func releaseSession() {
    timer?.cancel()
    player?.stop()
    manager?.stopScan()
    if let device { manager?.cancelPeripheralConnection(device) }
    manager?.delegate = nil
    if let context { owvr_drop(context) }
    context = nil
    for c in pending.values { c.resume(throwing: RingError("Session closed")) }
    pending.removeAll()
    onEvent = nil
  }
  private func send(_ message: [Any]) {
    DispatchQueue.main.async { [weak self] in self?.pump(message) }
  }
  private func pump(_ message: [Any]? = nil) {
    guard let context else { return }
    do {
      let input =
        try message.map {
          String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        } ?? ""
      guard let out = owvr_step(context, input),
        let batch = try JSONSerialization.jsonObject(with: Data(String(cString: out).utf8))
          as? [Any],
        let delay = batch.first as? Int, let rows = batch.last as? [[Any]]
      else { throw RingError("Invalid runtime reply") }
      timer?.cancel()
      if delay >= 0 {
        let item = DispatchWorkItem { [weak self] in self?.pump() }
        timer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: item)
      }
      for row in rows {
        switch row[0] as? String {
        case "event": if let event = row[1] as? Object { onEvent?(event) }
        case "result":
          if let c = pending.removeValue(forKey: row[1] as! Int) {
            if let error = row[2] as? String {
              c.resume(throwing: RingError(error))
            } else {
              c.resume(returning: row[3])
            }
          }
        case "store":
          values[row[1] as! String] = row[2] as? String
          try JSONEncoder().encode(values).write(to: settings, options: .atomic)
        case "listen": listen(row[1] as! Int, row[2] as! String, row[3])
        case "request":
          let id = row[1] as! Int
          do { try request(id, row[2] as! String, row[3]) } catch { fail(id) }
        default: break
        }
      }
    } catch { releaseSession() }
  }
  private func reply(_ id: Int, _ value: Any = NSNull()) { send(["reply", id, NSNull(), value]) }
  private func fail(_ id: Int) { send(["reply", id, true, NSNull()]) }
  private func emit(_ kind: String, _ value: Any) {
    if let id = listeners[kind] { send(["data", id, value]) }
  }
  private func clip(_ arg: Any) throws -> URL {
    guard let path = arg as? String else { throw RingError("Missing path") }
    let file = URL(fileURLWithPath: path)
    guard
      file.deletingLastPathComponent().standardizedFileURL.path
        == directory.standardizedFileURL.path,
      file.lastPathComponent.range(of: #"^[0-9]+\.wav(\.part)?$"#, options: .regularExpression)
        != nil,
      (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
    else { throw RingError("Invalid clip") }
    return file
  }
  private func request(_ id: Int, _ op: String, _ arg: Any) throws {
    let files = FileManager.default
    let a = arg as? [Any] ?? []
    switch op {
    case "permission":
      if manager == nil { manager = CBCentralManager(delegate: self, queue: .main) }
      reply(
        id, [CBManager.authorization != .denied && CBManager.authorization != .restricted, true])
    case "cancel":
      if let kind = listeners.first(where: { $0.value == arg as? Int })?.key {
        listeners[kind] = nil
        if kind == "scan" { manager?.stopScan() }
        if kind == "connect" { disconnect() }
      }
      reply(id)
    case "services":
      guard let device else {
        fail(id)
        return
      }
      discovery = id
      device.discoverServices(nil)
    case "mtu":
      guard let device else {
        fail(id)
        return
      }
      reply(id, device.maximumWriteValueLength(for: .withoutResponse))
    case "write":
      let index = a[0] as! Int
      guard device != nil, channels.indices.contains(index) else {
        fail(id)
        return
      }
      writes.append((id, channels[index], Data(a[1] as! [UInt8]), a[2] as! Bool))
      flush()
    case "folder": reply(id, files.fileExists(atPath: directory.path))
    case "mkdir":
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
      reply(id)
    case "save":
      guard let bytes = Data(base64Encoded: a[1] as! String) else {
        fail(id)
        return
      }
      try bytes.write(to: clip(a[0]), options: .atomic)
      reply(id)
    case "rename":
      try files.moveItem(at: clip(a[0]), to: clip(a[1]))
      reply(id)
    case "exists": reply(id, files.fileExists(atPath: try clip(arg).path))
    case "delete":
      try files.removeItem(at: clip(arg))
      reply(id)
    case "list":
      let urls = try files.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.fileSizeKey])
      reply(
        id,
        urls.compactMap { url -> [Any]? in
          guard url.pathExtension == "wav", (try? clip(url.path)) != nil,
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
          else { return nil }
          return [url.path, size]
        })
    case "play":
      let audio = try AVAudioPlayer(contentsOf: clip(arg))
      player = audio
      audio.delegate = self
      if audio.play() { reply(id) } else { fail(id) }
    case "stop":
      player?.stop()
      reply(id)
    default: fail(id)
    }
  }
  public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    send(["played"])
  }
  private func listen(_ id: Int, _ kind: String, _ arg: Any) {
    listeners[kind] = id
    if manager == nil { manager = CBCentralManager(delegate: self, queue: .main) }
    guard let manager else { return }
    switch kind {
    case "status": centralManagerDidUpdateState(manager)
    case "scan":
      if manager.state == .poweredOn {
        manager.scanForPeripherals(withServices: nil)
        // A ring already connected as a system input device may stop advertising.
        // The session still applies its device filter to these scan candidates.
        let hidService = CBUUID(string: "1812")
        for peripheral in manager.retrieveConnectedPeripherals(withServices: [hidService]) {
          emit(
            "scan",
            [
              peripheral.identifier.uuidString, peripheral.name ?? "", 0, "unknown",
              [hidService.uuidString.lowercased()], [UInt8](),
            ] as [Any])
        }
      } else {
        send(["error", id])
      }
    case "connect":
      let a = arg as! [Any]
      guard let uuid = UUID(uuidString: a[0] as! String),
        let target = manager.retrievePeripherals(withIdentifiers: [uuid]).first
      else {
        send(["error", id])
        return
      }
      device = target
      target.delegate = self
      manager.connect(target)
    case "notify":
      guard let index = arg as? Int, channels.indices.contains(index) else {
        send(["error", id])
        return
      }
      device?.setNotifyValue(true, for: channels[index])
    default: send(["error", id])
    }
  }

  public func centralManagerDidUpdateState(_ central: CBCentralManager) {
    let state: String
    switch central.state {
    case .poweredOn: state = "ready"
    case .poweredOff: state = "poweredOff"
    case .unauthorized: state = "unauthorized"
    case .unsupported: state = "unsupported"
    default: state = "unknown"
    }
    emit("status", state)
    if central.state != .poweredOn && device != nil { ended() }
  }
  public func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData data: [String: Any], rssi RSSI: NSNumber
  ) {
    let name = data[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? ""
    let services = (data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map {
      $0.uuidString.lowercased()
    }
    let manufacturer = data[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data()
    let availability =
      (data[CBAdvertisementDataIsConnectable] as? Bool) == false ? "unavailable" : "unknown"
    emit(
      "scan",
      [peripheral.identifier.uuidString, name, RSSI, availability, services, Array(manufacturer)]
        as [Any])
  }
  public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    if peripheral === device { emit("connect", "connected") }
  }
  public func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
  ) {
    if peripheral === device {
      logBluetoothFailure("Connect failed", error)
      ended()
    }
  }
  public func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    if peripheral === device {
      logBluetoothFailure("Peripheral disconnected", error)
      ended()
    }
  }

  private func logBluetoothFailure(_ operation: String, _ error: Error?) {
    guard let error = error as NSError? else {
      log.info("\(operation, privacy: .public)")
      return
    }
    log.error(
      "\(operation, privacy: .public): \(error.domain, privacy: .public) \(error.code, privacy: .public)"
    )
  }
  private func ended() {
    emit("connect", "disconnected")
    disconnect()
  }
  private func disconnect() {
    if let target = device {
      device = nil
      target.delegate = nil
      manager?.cancelPeripheralConnection(target)
    }
    if let id = discovery { fail(id) }
    discovery = nil
    remaining.removeAll()
    for write in writes { fail(write.0) }
    writes.removeAll()
    channels.removeAll()
    writing = false
    subscribed = false
  }
  public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
    guard p === device else { return }
    guard error == nil, let services = p.services, !services.isEmpty else {
      ended()
      return
    }
    remaining = Set(services.map { ObjectIdentifier($0) })
    for service in services { p.discoverCharacteristics(nil, for: service) }
  }
  public func peripheral(
    _ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    guard p === device, let id = discovery else { return }
    remaining.remove(ObjectIdentifier(service))
    guard remaining.isEmpty else { return }
    discovery = nil
    let rows: [[Any]] = (p.services ?? []).map { s in
      let chars: [[Any]] = (s.characteristics ?? []).map { c in
        let flags = c.properties
        channels.append(c)
        return [
          c.uuid.uuidString.lowercased(), flags.contains(.write),
          flags.contains(.writeWithoutResponse), flags.contains(.notify), channels.count - 1,
        ]
      }
      return [s.uuid.uuidString.lowercased(), chars]
    }
    reply(id, rows)
  }
  public func peripheral(
    _ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?
  ) {
    guard p === device else { return }
    if error != nil || !c.isNotifying {
      logBluetoothFailure("Notifications disabled", error)
      ended()
      return
    }
    subscribed = true
    flush()
  }
  private func flush() {
    guard let device, subscribed, !writing else { return }
    while let (id, c, data, ack) = writes.first {
      if ack {
        writing = true
        device.writeValue(data, for: c, type: .withResponse)
        return
      }
      guard device.canSendWriteWithoutResponse else { return }
      device.writeValue(data, for: c, type: .withoutResponse)
      writes.removeFirst()
      reply(id)
    }
  }
  public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { flush() }
  public func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
    guard p === device, writing, let write = writes.first, write.1 === c else { return }
    writes.removeFirst()
    writing = false
    if error == nil { reply(write.0) } else { fail(write.0) }
    flush()
  }
  public func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
    guard p === device, let data = c.value, error == nil else { return }
    emit("notify", Array(data))
  }
}
