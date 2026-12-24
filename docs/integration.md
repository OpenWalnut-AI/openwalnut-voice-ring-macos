# macOS integration

## Swift integration examples

Add the private SDK repo as a Swift package in Xcode and link its `VoiceRing` product to the app. Use the same SDK revision for the wrapper and its XCFramework. Add the Bluetooth usage description to the app bundle and enable the Bluetooth entitlement when the App Sandbox is on.

### Discover, connect and shut down

Keep the `Ring` instance in your main-actor view model. Feed events into the view model with `onEvent` and switch on `type` before inspecting `value`. In a SwiftUI app, call `scan` from the Scan button, then `select` from the discovered device row. Call `close` on sign-out or session teardown.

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

### Drive a measurement from an event

Use the same connected session. Add these cases to your existing handler so discovery and connection updates still reach the UI. Clear any old reading when starting a check. The app's Stop button calls `stopMeasurement`.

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

### Sync and use files

On a connected, idle ring, `try await ring.call("syncHistory") as? [Ring.Object]` returns recent samples. `try await ring.call("clips") as? [Ring.Object]` returns local file metadata. Use the `id` for playback and deletion commands. Keep the SDK's paths inside your app and use them only for user-authorized file actions. Use the [feature guide](./features.md) for the options and data flow for sleep, recording, touch, pinch and device settings.

See the [command reference](./api.md) for arguments and response schemas.
