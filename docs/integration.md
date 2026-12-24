# macOS integration

## Swift integration examples

1. Set the app deployment target to macOS 12 or newer and use Xcode with Swift 5.9 or newer. The supplied XCFramework supports Apple silicon and Intel.
2. In Xcode use **File → Add Package Dependencies**. Use the SDK repository URL and a pinned revision you can access, or add a complete local checkout. Add the **VoiceRing** product to the macOS app target. Keep `Package.swift` and `VoiceRingCore.xcframework` from the same revision.
3. Add **Privacy - Bluetooth Always Usage Description** (`NSBluetoothAlwaysUsageDescription`) to the host app's Info.plist. In a sandboxed target, open **Signing & Capabilities → App Sandbox**, enable Bluetooth and verify `com.apple.security.device.bluetooth` in the entitlements for both Debug and Release.
4. Launch the app and call `prepare` from the Scan action so the user can respond to the macOS Bluetooth prompt. The host owns permissions, account identity and recording consent.

Add this entry to the existing app Info.plist dictionary.

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Find and connect to your OpenWalnut Voice Ring.</string>
```

### Discover, connect and shut down

Keep the `Ring` instance in your main-actor view model. Feed events into the view model with `onEvent` and switch on `type` before inspecting `value`. In a SwiftUI app, call `scan` from the Scan button, then `select` from the discovered device row. Call `close` on sign-out or session teardown. The callback and SDK calls are main-actor isolated. Keep a stable account identifier and one live session at a time.

```swift
import VoiceRing

@MainActor
final class RingSession {
    private var ring: Ring?

    func scan(accountID: String, render: @escaping (Ring.Object) -> Void) async throws {
        if ring == nil {
            ring = try await Ring.open(account: accountID)
        }
        guard let ring else { return }
        ring.onEvent = render
        try await ring.call("prepare", ["request": true])
        try await ring.call("scan")
    }

    func select(_ id: String) async throws -> Ring.Object? {
        guard let ring else { return nil }
        return try await ring.call("connect", ["id": id]) as? Ring.Object
    }

    func close() async {
        await ring?.close()
        ring = nil
    }
}
```

### Reconnect and handle results

- Register the event handler before scanning. Insert or update each `found` row by `value.id`. Store the Mac's CoreBluetooth UUID as reported. An identifier from Android or another Mac may not resolve.
- Stop the loading indicator on `scanStopped` or `scanError`. Enable device controls only when the connect reply or a `state` event reports `connected: true`.
- On a later launch, call `state`. When `savedId` exists, call `prepare` and then `reconnect`. If reconnection fails, offer Scan and let the user select the device again. `disconnect` keeps the selection. `forget` removes it and clears saved shortcuts.
- `Ring.call` is `async throws` and accepts Swift dictionaries with JSON-compatible values. Check each result shape and handle `RingError` or other errors in the view model. Wait for one ring operation to finish before starting another. Cancel with the corresponding stop command when available. A lost connection should end any active progress UI.

### Drive a measurement from an event

Use the same connected session. Add these cases to your existing handler so discovery and connection updates still reach the UI. Clear any old reading when starting a check. The app's Stop button calls `stopMeasurement`. For heart rate use `kind: heartRate` and read `heartRate` in bpm. For blood oxygen use `kind: spo2` and read `oxygen` as a percentage. A start reply acknowledges the command. Only the matching final `vitals` event confirms a valid result.

```swift
import VoiceRing

@MainActor
func readTemperature(
    on ring: Ring
) async throws {
    try await ring.call("measure", ["kind": "temperature", "seconds": 10])
}

func renderTemperature(
    event: Ring.Object,
    showReading: (Double) -> Void,
    showFailure: (String) -> Void
) {
    guard event["type"] as? String == "vitals",
          let reading = event["value"] as? Ring.Object,
          reading["kind"] as? String == "temperature" else { return }

    if let error = reading["error"] as? String {
        showFailure(error)
    } else if (reading["completed"] as? Bool) == true,
              let raw = reading["temperature"] as? Double,
              raw.isFinite, raw > 0 {
        showReading(raw / 100)
    }
}
```

Call `renderTemperature` from your session's existing event handler. The SDK emits `vitals` and `state` for this operation. Maintain one handler per session and avoid attaching a new handler for each button press. For a production UI, route progress, completion, invalid readings, timeout and disconnection through the same measurement state.

### Read device information and configure the ring

Call these commands after `connected` becomes true. Update the UI from the returned state and subsequent `state` events.

| Task | Call and result |
| --- | --- |
| Battery, firmware and steps | Call `refresh`. Read `battery`, `firmware` and `steps`. Battery values 101 and 102 mean charging and charged. |
| Device details | Call `details`. Read `state.details.name`, `hardware`, `interval` in seconds and `chargingState`. |
| Set the ring clock | Call `syncTime` before comparing timestamps with the Mac. |
| Set the sampling interval | Call `interval` with `["seconds": 300]` for five minutes. The supported choices are 0, 60, 300, 600, 1200 and 1800 seconds. Read `details` again to confirm the change. |
| Rename or locate the ring | Call `rename` with `["name": "My Ring"]` for a 1–11 character printable ASCII name. Call `find` to request LED flashing and vibration when supported. |
| Clear counters or reset the device | Present confirmation before calling `clearSteps`, `clearHistory` or `factoryReset` with `["confirm": true]`. After an interrupted command, refresh the state before offering another attempt. |

For workout heart rate, call `sport` with `["kind": "running"]`, then render `state.sport.heartRate` and `averageHeartRate` when available. Walking and swimming are also supported. Call `stopSport` when the workout ends or is cancelled. A disconnect or a sport error should end the live display or mark it unavailable.

### Sync history and read sleep samples

Download history on a connected, idle ring. For the sleep query, take the ring off the charger. If the screen should first show previously synced readings, use `history` to read the SDK cache. Fetch once at a time and deduplicate repeated results by account, device and sample timestamp before persisting them.

```swift
import Foundation
import VoiceRing

enum HealthReadError: Error {
    case invalidHistory
    case invalidSleep
}

@MainActor
func syncHealth(on ring: Ring) async throws
    -> (samples: [Ring.Object], sleep: [Ring.Object]) {
    guard let samples = try await ring.call("syncHistory") as? [Ring.Object] else {
        throw HealthReadError.invalidHistory
    }
    let since = Int64(Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970 * 1000)
    guard let sleep = try await ring.call("sleep", ["since": since]) as? [Ring.Object] else {
        throw HealthReadError.invalidSleep
    }
    return (samples, sleep)
}
```

Convert history `timestamp` from Unix seconds. Convert sleep `at` and the `since` argument from Unix milliseconds. History is newest first and includes up to 80 recent samples. Read `sleep_stage` when present for awake, light, deep and REM states. The dedicated sleep reply contains sampled `source`, `at` and `asleep` values. An empty array after a valid, idle read means there are no samples to display. Surface thrown errors separately. The SDK exposes samples and stages without a vendor sleep score.

### Save, replay and delete a recording

Ask for recording permission in your app before issuing `startVoiceRecording`. The recording comes from the ring. Use `state.recording` for the active indicator, `state.hasAudio` to indicate that audio arrived, and the `levels` event for a waveform. On Stop, wait for `stopVoiceRecording` to finalize the local file. Keep the returned baseline from Start until Stop.

```swift
import VoiceRing

@MainActor
func beginRecording(on ring: Ring, consent: Bool) async throws -> Set<String>? {
    guard consent else { return nil }
    let clips = try await ring.call("clips") as? [Ring.Object] ?? []
    let previousIDs = Set(clips.compactMap { $0["id"] as? String })
    try await ring.call("startVoiceRecording", ["consent": true])
    return previousIDs
}

@MainActor
func finishRecording(on ring: Ring, previousIDs: Set<String>) async throws -> String? {
    try await ring.call("stopVoiceRecording")
    let clips = try await ring.call("clips") as? [Ring.Object] ?? []
    return clips.compactMap { $0["id"] as? String }.first { !previousIDs.contains($0) }
}
```

If a new ID is returned, pass `["id": id]` to `togglePlayback` once for automatic replay. If both the stop reply and the recording state change reach your view model, process each new clip once. Calling `togglePlayback` again stops the current clip. Compare `state.playing` with the clip's `path` for the play/stop label. Pass the ID to `deleteClip` after confirmation.

The local format is 8 kHz mono 16-bit WAV. The recording cap is one minute and the ring connection needs at least 240 bytes of BLE payload capacity. After disconnect or an automatic stop, inspect `voiceMessage` and `clips` for a newly saved or partial file. If no usable audio arrived, show that result and leave earlier recordings available. If the microphone stays live after stopping, call `stopMicrophone`.

### Recover a silent ring microphone

Use `recoverRecording` on a connected, idle ring only after the user agrees to restart the device and replace its current touch mode with hold-to-record. Pass the actual display dimensions in pixels. In AppKit, use `screen.convertRectToBacking(screen.frame).size` on the screen hosting the window. Use points for views and convert to physical pixels for ring settings.

```swift
import VoiceRing

@MainActor
func recoverRecording(on ring: Ring, consent: Bool, width: Int, height: Int) async throws {
    guard consent else { return }
    try await ring.call("recoverRecording", ["consent": true, "width": width, "height": height])
}
```

Wait for the command and recheck `state.connected` and `touchRecordingReady`. Ask the user to leave the touch surface alone during restart. Verify recovery with a new recording after reconnection. The recovery command does not start recording.

### Use touch, motion, pinch and system HID

| Feature | Usage on macOS |
| --- | --- |
| Touch and contact | Call `startTouch`. Handle `touch` for gesture codes and `contact` for position and press state. Call `stopTouch` when leaving the screen or before enabling hold-to-record. |
| Motion | Call `startImu`, then consume `motion` with `pitch`, `roll`, `yaw` and `magnitudeG`. Use `recenter` to set a new reference and `stopImu` to release the stream. |
| Pinch | Call `startPinch` with `["action": "ledBeacon", "sensitivity": "medium"]`. Watch `pinch.kind` for `single` or `doublePinch`. Call `stopPinch` with `["keepImu": false]` to stop both pinch and its motion stream. |
| OS-level HID | Call `readHid` and inspect `state.hid.touchMask` and `gestureMask`. Call `setHid` with `gestures`, a supported `mode` and actual display dimensions in pixels. Mode 4 for touch enables hold-to-record and requires consent. Mode 255 disables the selected category. |

macOS handles HID pairing and key routing. Check that the intended Mac app receives the key action after pairing. SDK touch and pinch events can be tested independently of system shortcuts. Android-specific pairing and shortcut capture are unavailable in this host.

## Troubleshoot on macOS

| Symptom | What to check |
| --- | --- |
| Bluetooth prompt did not appear | Confirm that the running app contains `NSBluetoothAlwaysUsageDescription`. In **System Settings → Privacy & Security → Bluetooth**, check the permission for that app. Verify the Bluetooth entitlement in the signed bundle if sandboxed. |
| First scan timed out during the system prompt | Wait until the user has completed the prompt, then retry `prepare` and `scan`. The SDK can time out while the system prompt is open. |
| Scan list is empty | Turn on Bluetooth, wake the ring and disconnect it from competing phones or apps. If a device is already connected as a macOS HID peripheral, the SDK also checks connected HID candidates. A row with RSSI 0 can come from this path. |
| A saved ring will not reconnect | Retry once after `prepare`. If it still fails, scan again and select the returned macOS UUID. Use `forget` only when the user wants to remove the saved link and shortcuts. |
| Measurement stops without a result | Check `vitals.error` and connection state. Stop the previous measurement or workout, wear the ring snugly and try again after the ring is idle. |
| History or sleep is empty | Verify the ring clock and timestamp units. Wait for busy operations and take the ring off the charger before retrying sleep. |
| Recording stops without a new file | Check `hasAudio`, `voiceMessage` and the clip IDs. If the ring never indicates recording, follow the recovery flow after consent. |
| Commands fail after sign-out | Wait for `close()` to finish, then open a session for the new account. Each session has its own saved settings and recordings. |

The SDK uses the app's Application Support directory under `OpenWalnutVoiceRing`. The location is inside the app container when sandboxed. Keep account identifiers, health readings, file paths and audio out of routine logs and analytics.
