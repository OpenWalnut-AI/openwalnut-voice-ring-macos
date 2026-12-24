# macOS SDK integration

Use the native Swift SDK to connect to the ring and add health, recording and gesture features to a Mac app.

[Setup](#swift-integration-examples) · [First connection](#discover-connect-and-shut-down) · [Feature examples](#choose-a-feature) · [Troubleshooting](#troubleshoot-on-macos) · [Command reference](./api.md)

## Swift integration examples

### Set up in Xcode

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

Keep one `Ring` instance in a main-actor view model for the signed-in account. Wire the Scan button to `scan()`, show a row for each `found` event and pass the selected row's ID to `connect(id:)`. After connecting, use the returned state to show battery and firmware. Close the session at sign-out.

```swift
import VoiceRing

@MainActor
final class RingSession {
    enum ConnectionError: Error {
        case connectionFailed
        case invalidState
    }

    let ring: Ring

    init(accountID: String, onEvent: @escaping (Ring.Object) -> Void) async throws {
        ring = try await Ring.open(account: accountID)
        ring.onEvent = onEvent
    }

    func scan() async throws {
        try await ring.call("prepare", ["request": true])
        try await ring.call("scan")
    }

    func connect(id: String) async throws -> Ring.Object {
        guard let state = try await ring.call("connect", ["id": id]) as? Ring.Object,
              state["connected"] as? Bool == true else {
            throw ConnectionError.connectionFailed
        }
        guard let refreshed = try await ring.call("refresh") as? Ring.Object else {
            throw ConnectionError.invalidState
        }
        return refreshed
    }

    func close() async {
        await ring.close()
    }
}
```

A scan delivers device rows through `onEvent`. This is what a device event contains after decoding the Swift dictionary.

```json
{
  "type": "found",
  "value": {
    "id": "8B1D9A1E-376F-4E4D-9900-1B4F7DE2B9E2",
    "name": "OpenWalnut Voice Ring",
    "rssi": -52
  }
}
```

| What you receive | What the app should do |
| --- | --- |
| `found` | Insert or update a row by `value.id`. Use the UUID returned by macOS when the user selects the row. |
| `scanStopped` | Stop the loading indicator. If there are no rows, offer a rescan. |
| `scanError` | Stop the loading indicator and show Bluetooth troubleshooting. |
| `state` | Render from `value`. Enable device controls when `connected` is true. Clear active device progress on disconnect. |

### Reconnect and handle results

On a later launch, call `state` to check for a `savedId`. If one exists, call `prepare` and then `reconnect`. If reconnection fails, offer Scan so the user can select the ring again. A macOS UUID can differ from an identifier reported by another host. `disconnect` keeps the selection. `forget` removes it and clears saved shortcuts.

`Ring.call` accepts Swift dictionaries with JSON-compatible values and can throw. Update the UI from the current state and relevant events. Run one device operation at a time and use the corresponding stop command to cancel active work.

## Choose a feature

| Feature | First call | What to wait for |
| --- | --- | --- |
| Heart rate, blood oxygen or temperature | [`measure`](#drive-a-measurement-from-an-event) | A matching terminal `vitals` event with a valid reading. |
| Battery, firmware or sampling interval | [`refresh`, `details` or `interval`](#read-device-information-and-configure-the-ring) | The returned state. |
| Health history or sleep | [`syncHistory` or `sleep`](#sync-history-and-read-sleep-samples) | A sample array. Show No data for an empty result. |
| Voice recording | [`startVoiceRecording`](#save-replay-and-delete-a-recording) | Recording state and audio. After stop, check for a new clip ID. |
| Touch, motion or pinch | [`startTouch`, `startImu` or `startPinch`](#use-touch-motion-pinch-and-system-hid) | The corresponding event stream. Stop when the feature closes. |

### Drive a measurement from an event

Wear the ring snugly and keep the hand still. Clear the previous reading before starting. Use the same connected session and route updates through its existing handler.

| Reading | `kind` | Example duration | Value in `vitals` |
| --- | --- | --- | --- |
| Heart rate | `heartRate` | 30 seconds | `heartRate` in beats per minute. |
| Blood oxygen | `spo2` | 30 seconds | `oxygen` as a percentage from 1 to 100. |
| Temperature | `temperature` | 10 seconds | `temperature / 100` in °C. |

Show the start reply as an active check. Use `progress` if present. Finish when a matching event supplies an `error` or `completed: true`. For a completion with no valid reading, show that outcome and let the user retry.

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
    showFailure: (String) -> Void,
    showNoReading: () -> Void
) {
    guard event["type"] as? String == "vitals",
          let reading = event["value"] as? Ring.Object,
          reading["kind"] as? String == "temperature" else { return }

    if let error = reading["error"] as? String {
        showFailure(error)
    } else if (reading["completed"] as? Bool) == true {
        guard let raw = reading["temperature"] as? Double, raw.isFinite, raw > 0 else {
            showNoReading()
            return
        }
        showReading(raw / 100)
    }
}
```

Call `renderTemperature` from your existing handler while a temperature check is active. The Stop button calls `stopMeasurement`. Handle a missing terminal event by ending the progress UI and stopping the measurement if the link is still active. A disconnected session can offer reconnect and retry.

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

| Field | Unit | Convert to Swift `Date` |
| --- | --- | --- |
| History `timestamp` | Unix seconds | `Date(timeIntervalSince1970: timestamp)` |
| Sleep `at` and clip `at` | Unix milliseconds | `Date(timeIntervalSince1970: milliseconds / 1000)` |

Pass the sleep `since` argument in Unix milliseconds. History is newest first and includes up to 80 recent samples. Read `sleep_stage` when present for awake, light, deep and REM states. The dedicated sleep reply contains sampled `source`, `at` and `asleep` values. An empty array after a valid, idle read means there are no samples to display. Surface thrown errors separately. The SDK exposes samples and stages without a vendor sleep score.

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

## Verify your integration

| Check | Expected result |
| --- | --- |
| Scan and select a physical ring | A device row appears and battery and firmware load after selection. |
| Reopen the app with the same account | The saved ring reconnects, or the Scan action stays available if the device is out of range. |
| Start and stop a measurement | The progress UI closes on a final reading, error or user cancellation. |
| Sync history twice | The same sample appears once in the app's history. An empty sleep query shows No data. |
| Record, save and play with consent | A new clip ID appears and replays once. Earlier clips stay available. |
| Close or switch accounts | Active device work ends and the new session loads its own saved settings. |

Use the [feature guide](./features.md) for common result shapes and the [SDK demo](../README.md#run-the-desktop-demo) to compare behavior.
