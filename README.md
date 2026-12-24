# OpenWalnut Voice Ring for macOS

[Integration examples](docs/integration.md) · [Feature guide](docs/features.md) · [Command reference](docs/api.md)

Native Swift package for macOS 12+, Swift 5.9+, arm64 and x86_64. The package includes a protected static XCFramework and uses CoreBluetooth and AVFoundation. No Flutter installation is needed. Keep the QuickJS license with distributions.

## Run the desktop demo

Build the SwiftUI demo from this repository on macOS.

```sh
./build-desktop.sh
open "artifacts/OpenWalnut Voice Ring Native.app"
```

The local app bundle uses an ad hoc signature. To build a universal app, pass `--arch arm64 --arch x86_64` to the build script.

Select **Scan** and grant Bluetooth access when macOS prompts. Choose **Connect** for a discovered ring. The status panel shows battery, firmware and steps. Use **Sync history** to read the ring's sample count. The measurement and touch controls show live results when supported by the firmware. The recordings panel asks for consent, stores files locally and plays the latest clip after saving. The language picker switches between English and Simplified Chinese.

Use **One-click test** to check initialization, Bluetooth, connection, battery, firmware, steps, device details, history sync, sleep samples and the saved recording list. Select **Ring worn · Run all checks** to also test blood oxygen, heart rate and temperature. Test measurements rely on the ring's final reading. Empty history is shown as No data. Recording and touch capture are available as separate manual tests.

Use **Stop test** to cancel queued checks and stop an active measurement. A history read may finish before the test stops. **Export report** saves each check's status, reason and duration as JSON. Readings, device identifiers and recordings stay out of the export.

The full test runs heart rate, temperature and blood oxygen before downloading history. When the ring disconnects, the demo can reconnect to the saved device and retry the interrupted check once, with up to four reconnection attempts per run. An interrupted heart rate check uses a 10-second cycle after reconnection. Each measurement requires a completed reading to pass. If a measurement cannot be stopped, the checks that need an idle ring are skipped and the local recording list can still be checked.

The sleep check first looks for sleep samples from the last seven days in synced history, then tries a dedicated read when the ring can provide one. An empty result appears as **No data**. A skipped row shows its reason, such as measurements excluded, a failed prerequisite, or cancellation.

## Build and run the CLI

Use Xcode command line tools. Run the offline tests with swift test. Build the CLI with ./build.sh to embed its Bluetooth usage description. Run the following commands from the repository root.

```sh
./build.sh
.build/release/ring-demo state clips
.build/release/ring-demo 'prepare={"request":true}' scan wait=15
.build/release/ring-demo prepare 'connect={"id":"REPLACE-WITH-UUID"}' refresh syncHistory disconnect
```

Replace the UUID with the ID printed by the scanner. The CLI accepts an ordered sequence of commands with optional JSON arguments. It prints events and results locally, including identifiers and health data. Keep logs private.

## Integrate

Add this directory or the Git repository as a Swift package. Link the VoiceRing product. Add NSBluetoothAlwaysUsageDescription to your app Info.plist. For sandboxed apps enable com.apple.security.device.bluetooth in both Debug and Release. Use one session on the main actor.

```swift
import VoiceRing

@MainActor func scan(account: String) async throws -> Ring {
    let ring = try await Ring.open(account: account)
    ring.onEvent = { event in
        // Handle found, state and measurement events.
    }
    try await ring.call("prepare", ["request": true])
    try await ring.call("scan")
    return ring
}
```

Select the ID from a found event and call `try await ring.call("connect", ["id": selectedID])`. Each call returns a JSON-compatible value or throws. Call `await ring.close()` before switching accounts. See the [API reference](docs/api.md). Recordings and settings stay under Application Support/OpenWalnutVoiceRing. Never start recording or change the touch mode without explicit consent. Check clips after stopping and use togglePlayback with the new ID. OS-level keyboard capture and Android pairing commands are excluded.
