import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DemoDelegate: NSObject, NSApplicationDelegate {
  let model = RingModel()

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    Task {
      await model.close()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

@main
struct DesktopDemo: App {
  @NSApplicationDelegateAdaptor(DemoDelegate.self) private var delegate

  var body: some Scene {
    WindowGroup("OpenWalnut Voice Ring") {
      DemoView(model: delegate.model)
        .frame(minWidth: 760, minHeight: 560)
        .task { await delegate.model.setup() }
    }
    .commands {
      CommandGroup(replacing: .newItem) {}
    }
  }
}

private struct DemoView: View {
  @ObservedObject var model: RingModel
  @State private var recordingConsent = false
  @State private var selectTestMode = false
  @State private var showingReportExporter = false
  @State private var reportDocument: CheckReportDocument?

  private var hardwareBusy: Bool { model.busy || model.recording || model.reading != nil }

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      HSplitView {
        sidebar.frame(minWidth: 245, idealWidth: 270, maxWidth: 340)
        workspace.frame(minWidth: 460)
      }
      Divider()
      footer
    }
    .tint(Color(red: 0.08, green: 0.44, blue: 0.39))
    .alert(t("One-click test", "一键测试"), isPresented: $selectTestMode) {
      Button(t("Ring worn · Run all checks", "已戴好戒指 · 运行全部测试")) {
        model.runChecks(includeMeasurements: true)
      }
      Button(t("Only test connection and data", "只检查连接和数据")) {
        model.runChecks(includeMeasurements: false)
      }
      Button(t("Cancel", "取消"), role: .cancel) {}
    } message: {
      Text(
        t(
          "Wear the ring and leave the charger before testing heart rate, oxygen and temperature.",
          "测量心率、血氧和温度前，请将戒指取下充电座并戴好。"))
    }
    .fileExporter(
      isPresented: $showingReportExporter, document: reportDocument, contentType: .json,
      defaultFilename: "voice-ring-checks.json"
    ) { result in
      switch result {
      case .success: model.reportSaved()
      case .failure(let error): model.reportExportFailed(error)
      }
    }
    .confirmationDialog(
      t("Record from the ring?", "使用戒指录音？"), isPresented: $recordingConsent,
      titleVisibility: .visible
    ) {
      Button(t("Start recording", "开始录音")) { model.startRecording() }
      Button(t("Cancel", "取消"), role: .cancel) {}
    } message: {
      Text(
        t("Audio stays on this Mac. Choose Stop and save when finished.", "录音保存在本机。录完后请选择「停止并保存」。"))
    }
  }

  private var header: some View {
    HStack(spacing: 14) {
      Image(systemName: "waveform.circle.fill")
        .font(.system(size: 32))
        .foregroundColor(.teal)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text("OpenWalnut Voice Ring").font(.title2.bold())
        Text(t("Native macOS demo", "macOS 原生测试"))
          .font(.subheadline).foregroundColor(.secondary)
      }
      Spacer()
      Picker(t("Language", "语言"), selection: $model.language) {
        Text("English").tag("en")
        Text("简体中文").tag("zh-Hans")
      }
      .labelsHidden()
      .frame(width: 116)
    }
    .padding(.horizontal, 22)
    .padding(.vertical, 16)
  }

  private var sidebar: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        HStack {
          Text(t("Devices", "设备")).font(.headline)
          Spacer()
          if model.scanning {
            Button(t("Stop scan", "停止扫描")) { model.stopScan() }
              .disabled(model.busy)
          } else {
            Button(t("Scan", "扫描")) { model.scan() }
              .buttonStyle(.borderedProminent)
              .disabled(model.busy || model.connected || !model.isReady)
          }
        }

        if !model.isReady && !model.busy {
          Button(t("Retry setup", "重试初始化")) { Task { await model.setup() } }
        }

        if model.devices.isEmpty {
          Text(
            model.scanning
              ? t("Looking for nearby rings…", "正在查找附近的戒指…")
              : t("Wake the ring and keep it close to your Mac.", "请唤醒戒指并靠近 Mac。")
          )
          .font(.callout)
          .foregroundColor(.secondary)
        }

        ForEach(model.devices) { device in
          HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
              Text(device.name).fontWeight(.medium)
              Text(device.rssi == 0 ? t("Connected to macOS", "已连接到 macOS") : "\(device.rssi) dBm")
                .font(.caption.monospacedDigit()).foregroundColor(
                  .secondary)
            }
            Spacer()
            Button(t("Connect", "连接")) { model.connect(device) }
              .disabled(model.busy || model.connected)
          }
        }

        Divider()

        if model.connected {
          Button(t("Disconnect", "断开连接")) { model.command("disconnect") }
            .disabled(hardwareBusy)
        } else if model.canReconnect {
          Button(t("Reconnect saved ring", "重连已保存的戒指")) { model.connect(nil) }
            .disabled(model.busy || model.scanning)
        }
      }
      .padding(20)
    }
    .background(Color(nsColor: .controlBackgroundColor))
  }

  private var workspace: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        checkPanel
        GroupBox {
          VStack(alignment: .leading, spacing: 14) {
            HStack {
              stat(t("Battery", "电量"), battery)
              stat(t("Firmware", "固件"), model.state["firmware"] as? String ?? "—")
              stat(t("Steps", "步数"), number(model.state["steps"]))
            }
            HStack {
              Button(t("Refresh", "刷新")) { model.command("refresh") }
              Button(t("Sync history", "同步历史")) { model.syncHistory() }
              if let count = model.historyCount {
                Text(t("\(count) samples", "\(count) 条记录"))
                  .font(.caption)
                  .foregroundColor(.secondary)
              }
            }
            .disabled(!model.connected || hardwareBusy)
          }
          .padding(8)
        } label: {
          Label(t("Ring status", "戒指状态"), systemImage: "circle.dotted")
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            HStack {
              measurementButton(.heartRate)
              measurementButton(.spo2)
              measurementButton(.temperature)
            }
            if let active = model.reading {
              HStack {
                ProgressView().controlSize(.small)
                Text(t(active.label.0, active.label.1))
                Spacer()
                Button(t("Stop", "停止")) { model.stopMeasurement() }.disabled(model.busy)
              }
            }
            if !model.measurements.isEmpty {
              Text(measurementSummary).font(.callout.monospacedDigit())
            }
            Divider()
            HStack {
              Button(model.touching ? t("Stop touch test", "停止触摸测试") : t("Test touch", "测试触摸")) {
                model.command(model.touching ? "stopTouch" : "startTouch")
              }
              .disabled(!model.connected || hardwareBusy)
              if let touch = model.touchCode {
                Text(t("Last touch code \(touch)", "最近触摸事件 \(touch)"))
                  .foregroundColor(.secondary).font(.callout)
              }
            }
          }
          .padding(8)
        } label: {
          Label(t("Measurements and touch", "测量与触摸"), systemImage: "waveform.path.ecg")
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            HStack {
              if model.recording {
                Label(t("Recording", "录音中"), systemImage: "record.circle.fill")
                  .foregroundColor(.red)
                Button(t("Stop and save", "停止并保存")) { model.stopRecording() }
                  .disabled(model.busy)
              } else {
                Button(t("Record", "录音")) { recordingConsent = true }
                  .disabled(!model.connected || hardwareBusy || model.touching)
              }
            }
            if model.clips.isEmpty {
              Text(t("Saved clips appear here.", "保存的录音会显示在这里。"))
                .font(.callout).foregroundColor(.secondary)
            }
            ForEach(model.clips) { clip in
              HStack {
                if let date = clip.recordedAt {
                  Text(date, format: .dateTime.month().day().hour().minute().second())
                } else {
                  Text(t("Voice clip", "语音片段"))
                }
                if let duration = clip.duration {
                  Text("\(duration.formatted(.number.precision(.fractionLength(1)))) s")
                    .foregroundColor(.secondary)
                }
                Spacer()
                Button(model.playing == clip.id ? t("Stop", "停止") : t("Play", "播放")) {
                  model.play(clip)
                }
                .disabled(hardwareBusy)
              }
            }
          }
          .padding(8)
        } label: {
          Label(t("Voice recordings", "语音录音"), systemImage: "mic")
        }
      }
      .padding(20)
    }
  }

  private var checkPanel: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          if model.checking {
            Button(t("Stop test", "停止测试")) { model.stopChecks() }
              .disabled(model.stoppingChecks)
          } else {
            Button(t("One-click test", "一键测试")) {
              selectTestMode = true
            }
            .buttonStyle(.borderedProminent)
            .disabled(hardwareBusy || model.scanning || model.touching || !model.isReady)
          }
          if model.checkReport != nil {
            Button(t("Export report", "导出报告")) { exportReport() }
          }
          Spacer()
          if !model.checks.isEmpty {
            let done = model.checks.filter {
              $0.result.status != .pending && $0.result.status != .running
            }.count
            Text("\(done) / \(model.checks.count)").font(.callout.monospacedDigit())
          }
        }

        if model.checks.isEmpty {
          Text(t("Check connection, device data and saved records.", "检查连接、设备数据和已保存的记录。"))
            .font(.callout).foregroundColor(.secondary)
        } else {
          ForEach(model.checks) { check in
            HStack(alignment: .top, spacing: 10) {
              if check.result.status == .running {
                ProgressView().controlSize(.small).frame(width: 14)
              } else {
                Image(systemName: checkGlyph(check.result.status))
                  .foregroundColor(checkColor(check.result.status)).frame(width: 14)
                  .accessibilityHidden(true)
              }
              VStack(alignment: .leading, spacing: 3) {
                Text(t(check.id.label.0, check.id.label.1))
                if let detail = check.detail {
                  Text(detail).font(.caption).foregroundColor(.secondary)
                }
              }
              Spacer()
              Text(t(check.result.status.label.0, check.result.status.label.1))
                .font(.caption).foregroundColor(checkColor(check.result.status))
            }
          }
        }
      }
      .padding(8)
      .frame(maxWidth: .infinity, alignment: .leading)
    } label: {
      Label(t("Automatic checks", "自动检查"), systemImage: "checklist")
    }
  }

  private func checkGlyph(_ status: RingCheck.Status) -> String {
    switch status {
    case .passed: return "checkmark.circle.fill"
    case .failed: return "exclamationmark.circle.fill"
    case .noData: return "tray"
    case .skipped: return "minus.circle"
    case .pending, .running: return "circle"
    }
  }

  private func checkColor(_ status: RingCheck.Status) -> Color {
    switch status {
    case .passed: return .teal
    case .failed: return .red
    default: return .secondary
    }
  }

  private func exportReport() {
    guard let data = model.reportData() else { return }
    reportDocument = CheckReportDocument(data: data)
    showingReportExporter = true
  }

  private var footer: some View {
    HStack(spacing: 10) {
      if model.busy {
        ProgressView().controlSize(.small)
      } else {
        Image(systemName: model.connected ? "checkmark.circle.fill" : "circle")
          .foregroundColor(model.connected ? .teal : .secondary)
          .accessibilityHidden(true)
      }
      Text(
        model.failure
          ?? (model.message.isEmpty
            ? (model.connected ? t("Connected", "已连接") : t("Ready to scan", "可以开始扫描"))
            : model.message)
      )
      .font(.callout)
      .foregroundColor(model.failure == nil ? .secondary : .red)
      Spacer()
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
  }

  private func t(_ english: String, _ chinese: String) -> String { model.text(english, chinese) }

  private func measurementButton(_ kind: RingModel.Reading) -> some View {
    Button(t(kind.label.0, kind.label.1)) { model.startMeasurement(kind) }
      .disabled(!model.connected || hardwareBusy)
  }

  private func stat(_ label: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label).font(.caption).foregroundColor(.secondary)
      Text(value).font(.title3.monospacedDigit())
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func number(_ value: Any?, unit: String = "") -> String {
    guard let number = value as? Int, number >= 0 else { return "—" }
    return "\(number)\(unit)"
  }

  private var battery: String {
    switch model.state["battery"] as? Int {
    case 101: return t("Charging", "充电中")
    case 102: return t("Charged", "已充满")
    default: return number(model.state["battery"], unit: "%")
    }
  }

  private var measurementSummary: String {
    let result = model.measurements
    let temperature =
      (result["temperature"] as? Double).map { "\(($0 / 100).formatted()) °C" } ?? "—"
    return [
      number(result["heartRate"], unit: " bpm"),
      number(result["oxygen"], unit: "%"),
      temperature,
    ].joined(separator: "  ·  ")
  }
}

private struct CheckReportDocument: FileDocument {
  static var readableContentTypes: [UTType] { [.json] }
  let data: Data

  init(data: Data) { self.data = data }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else {
      throw CocoaError(.fileReadCorruptFile)
    }
    self.data = data
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}
