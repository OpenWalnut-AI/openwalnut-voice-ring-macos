import Foundation
import VoiceRing

@main struct Demo {
  @MainActor static func main() async throws {
    let ring = try await Ring.open(account: "demo")
    ring.onEvent = { print($0) }
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      if args.isEmpty { print(try await ring.call("state")) }
      for arg in args {
        let pair = arg.split(separator: "=", maxSplits: 1)
        guard let name = pair.first else { continue }
        if name == "wait", pair.count == 2, let seconds = UInt64(pair[1]), seconds <= 3600 {
          try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
          continue
        }
        let options =
          pair.count == 2
          ? try JSONSerialization.jsonObject(with: Data(pair[1].utf8)) as? Ring.Object : [:]
        print(try await ring.call(String(name), options ?? [:]))
      }
    } catch {
      await ring.close()
      throw error
    }
    await ring.close()
  }
}
