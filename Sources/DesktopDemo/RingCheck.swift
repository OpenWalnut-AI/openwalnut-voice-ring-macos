import Foundation
import VoiceRing

struct RingCheck: Identifiable {
  enum Kind: String, CaseIterable, Encodable {
    case initialization, bluetooth, connection, battery, firmware, steps, details
    case history, sleep, clips, spo2, heartRate, temperature

    var reading: RingModel.Reading? { RingModel.Reading(rawValue: rawValue) }

    var label: (String, String) {
      switch self {
      case .initialization: return ("Initialization", "初始化")
      case .bluetooth: return ("Bluetooth", "蓝牙权限")
      case .connection: return ("Connection", "设备连接")
      case .battery: return ("Battery", "电量读取")
      case .firmware: return ("Firmware", "固件版本")
      case .steps: return ("Steps", "步数读取")
      case .details: return ("Device details", "设备信息")
      case .history: return ("History sync", "历史同步")
      case .sleep: return ("Sleep history", "睡眠记录")
      case .clips: return ("Saved recordings", "录音列表")
      case .spo2: return ("Blood oxygen", "血氧")
      case .heartRate: return ("Heart rate", "心率")
      case .temperature: return ("Temperature", "温度")
      }
    }
  }

  enum Status: String, Encodable {
    case pending, running, passed, failed, noData, skipped

    var label: (String, String) {
      switch self {
      case .pending: return ("Pending", "待测")
      case .running: return ("Running", "进行中")
      case .passed: return ("Passed", "通过")
      case .failed: return ("Failed", "失败")
      case .noData: return ("No data", "无数据")
      case .skipped: return ("Skipped", "跳过")
      }
    }
  }

  struct Result: Encodable {
    let id: Kind
    var status: Status = .pending
    var reason: String?
    var durationMs: Int?
  }

  var result: Result
  var detail: String?
  var id: Kind { result.id }

  init(_ kind: Kind) { result = Result(id: kind) }
}

enum CheckError: String, LocalizedError {
  case invalidResponse, noData, notSelected, cancelled, dependency
  case selectDevice, disconnected, noFinal, noReading, sensorBusy, stopFailed, noSleepSamples,
    charging

  var errorDescription: String? { label.0 }

  var label: (String, String) {
    switch self {
    case .invalidResponse: return ("Unexpected SDK response.", "SDK 返回格式无效。")
    case .noData: return ("No data available.", "暂无数据。")
    case .noSleepSamples:
      return (
        "No sleep samples in the last 7 days. Wear the ring overnight and sync again.",
        "最近 7 天没有睡眠采样。请佩戴戒指过夜后再次同步。"
      )
    case .charging:
      return ("Take the ring off the charger and run the test again.", "请取下正在充电的戒指后重新测试。")
    case .notSelected: return ("Measurement checks were excluded.", "未选择测量测试。")
    case .cancelled: return ("Test stopped.", "测试已停止。")
    case .dependency: return ("An earlier required check did not pass.", "前置检查未通过。")
    case .selectDevice: return ("Scan and select a ring first.", "请先扫描并选择戒指。")
    case .disconnected: return ("The ring disconnected.", "戒指已断开。")
    case .noFinal: return ("No final reading arrived.", "未收到最终测量结果。")
    case .noReading: return ("The ring returned no valid reading.", "戒指未返回有效读数。")
    case .sensorBusy: return ("The ring sensor is busy.", "戒指传感器正忙。")
    case .stopFailed: return ("The measurement could not be stopped.", "无法停止测量。")
    }
  }
}

struct RingCheckReport: Encodable {
  let schema = 1
  let host = "macOS Native"
  let startedAt: Date
  let endedAt: Date
  let rows: [RingCheck.Result]
}
