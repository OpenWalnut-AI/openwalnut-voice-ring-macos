import VoiceRing
import XCTest

final class RingTests: XCTestCase {
  @MainActor func testSession() async throws {
    let ring = try await Ring.open(account: "offline")
    let state = try await ring.call("state") as? Ring.Object
    XCTAssertEqual(state?["connected"] as? Bool, false)
    let clips = try await ring.call("clips")
    XCTAssertTrue(clips is [Any])
    do {
      try await ring.call("recoverRecording")
      XCTFail()
    } catch {}
    await ring.close()
    do {
      try await ring.call("state")
      XCTFail()
    } catch {}
  }
}
