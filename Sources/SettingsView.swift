import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var camera: Camera
    @ObservedObject var gimbal: Gimbal
    @Binding var assist: PreviewRenderer.Assist
    @Binding var guides: Guides
    @Binding var speedInAngle: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @AppStorage("warmLenses") private var warmLenses = true
    @AppStorage("fastPreview") private var fastPreview = true
    @AppStorage("showCandidate") private var showCandidate = true
    @AppStorage("lensCycle") private var lensCycle = CameraScreen.defaultCycle
    @State private var lutName: String?
    @State private var lutError: String?

    var body: some View {
        NavigationStack {
            Form {
                gimbalSection
                cycleSection
                recordSection
                monitorSection
                guideSection
            }
            .navigationTitle("設定")
            .onChange(of: warmLenses) { camera.refreshWarm() }
            .onChange(of: lensCycle) { camera.refreshWarm() }
            .onChange(of: fastPreview) { camera.refreshWarm() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data]) { load($0) }
        }
    }

    private func pick<T: Hashable>(_ key: WritableKeyPath<RecordSettings, T>) -> Binding<T> {
        Binding(get: { camera.settings[keyPath: key] }, set: { v in camera.change { $0[keyPath: key] = v } })
    }

    private var recordSection: some View {
        Section("収録") {
            Picker("コーデック", selection: pick(\.codec)) { ForEach(Codec.allCases) { Text($0.rawValue).tag($0) } }
            Picker("解像度", selection: pick(\.resolution)) { ForEach(Resolution.allCases) { Text($0.rawValue).tag($0) } }
            Picker("フレームレート", selection: pick(\.rate)) { ForEach(FrameRate.allCases) { Text($0.label).tag($0) } }
            Picker("色空間", selection: pick(\.color)) { ForEach(ColorMode.allCases) { Text($0.rawValue).tag($0) } }
            Picker("手ブレ補正", selection: pick(\.stabilization)) { ForEach(Stabilization.allCases) { Text($0.rawValue).tag($0) } }
            Toggle("シャッターを角度で表示", isOn: $speedInAngle)
            if let message = camera.message { Text(message).font(.footnote).foregroundStyle(.orange) }
        }
        .disabled(camera.isRecording)
    }

    private var cycleSection: some View {
        Section {
            Toggle("複数カメラの同時起動", isOn: $warmLenses).disabled(camera.isRecording)
            if !camera.warmNote.isEmpty { Text(camera.warmNote).font(.footnote).foregroundStyle(.secondary) }
            ForEach(Lens.all) { l in
                Toggle(l.name, isOn: Binding(get: { cycle.contains(l.name) }, set: { on in
                    var names = cycle
                    if on { names.insert(l.name) } else { names.remove(l.name) }
                    lensCycle = Lens.all.map(\.name).filter { names.contains($0) }.joined(separator: ",")
                }))
            }
        } header: { Text("ホイール押し込みで切り替えるレンズ") } footer: {
            Text("押すたびに、オンのレンズを上から順に切り替えます。レンズの一覧では、順番が黄色い数字で付きます。「複数カメラの同時起動」をオンにすると、選んだレンズのカメラを全部起動しておくので、すぐ切り替わります。電池の減りと発熱は増えます。")
        }
    }

    private var cycle: Set<String> { Set(lensCycle.split(separator: ",").map(String.init)) }

    private var monitorSection: some View {
        Section {
            Toggle("表示の遅れを減らす", isOn: $fastPreview).disabled(camera.isRecording)
            Toggle("ゼブラ（白飛びの警告）", isOn: $assist.zebra)
            if assist.zebra {
                Picker("ゼブラの明るさ", selection: $assist.zebraLevel) {
                    ForEach([0.75, 0.8, 0.85, 0.9, 0.95, 1.0], id: \.self) { Text("\(Int($0 * 100))%").tag($0) }
                }
            }
            Toggle("ピーキング（ピントの強調）", isOn: $assist.peaking)
            Toggle("フォルスカラー（露出の色分け）", isOn: $assist.falseColor)
            Toggle("Logを見やすく表示", isOn: $assist.logAssist)
            Button(lutName.map { "LUT: \($0)" } ?? "LUTを読み込む（.cube）") { importing = true }
            if lutName != nil { Toggle("LUTを表示に適用", isOn: $assist.lut) }
            if let lutError { Text(lutError).font(.footnote).foregroundStyle(.orange) }
            Picker("アナモルフィック", selection: $assist.squeeze) {
                ForEach([1.0, 1.33, 1.55, 2.0], id: \.self) { Text($0 == 1 ? "なし" : String(format: "%.2f×", $0)).tag($0) }
            }
        } header: { Text("モニター") } footer: { Text("「表示の遅れを減らす」は、収録の2倍の速さでカメラを動かし、録画には1コマおきに残します。シャッターは遅くできる限度が半分になるため、暗い場所ではノイズが増えます。30fps以下で、カメラが対応している形式のときだけ働きます。ほかの項目は表示だけに掛かります。") }
    }

    private var guideSection: some View {
        Section("ガイド") {
            Toggle("三分割線", isOn: $guides.thirds)
            Toggle("中央の十字", isOn: $guides.center)
            Picker("フレーム枠", selection: $guides.frame) {
                ForEach(Guides.frames, id: \.0) { Text($0.0).tag($0.1) }
            }
        }
    }

    // MARK: ジンバル

    private var gimbalSection: some View {
        Section {
            HStack {
                Text(statusText)
                Spacer()
                switch gimbal.status {
                case .off, .failed: Button("接続") { gimbal.connect() }
                case .searching, .connecting: ProgressView()
                case .connected: Button("切断", role: .destructive) { gimbal.disconnect() }
                }
            }
            if gimbal.status == .connected {
                LabeledContent("受信", value: "\(gimbal.byteCount)バイト / 解析 \(gimbal.frameCount)件")
                if let type = gimbal.gimbalType { LabeledContent("機種番号", value: String(format: "0x%02X", type)) }
                learning
                Toggle("録画ボタンを使う（1回で写真、2回で録画開始）", isOn: $gimbal.useButtons)
                Button(gimbal.measuring ? "測っています…" : gimbal.response == nil ? "7Pの反応を測る（約8秒）" : "7Pの反応を測り直す（約8秒）") {
                    camera.track(at: CGPoint(x: 0.5, y: 0.5))
                    gimbal.measure()
                }.disabled(!gimbal.canSend || gimbal.measuring || gimbal.trackingEnabled)
                Text(gimbal.measureResult ?? "動かない物を画面の中央に映し、7Pを机などに固定して押してください。首が左右に少し動きます。測らなくても追尾できます。揺れが気になるときに使ってください。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("首振りテスト（1秒だけ右へ）") { gimbal.nudge() }.disabled(!gimbal.canSend)
                Button("首振りテスト（1秒だけ上へ）") { gimbal.nudge(up: true) }.disabled(!gimbal.canSend)
                Toggle("被写体を追尾", isOn: $gimbal.trackingEnabled).disabled(!gimbal.canSend)
                Toggle("引き金を引く前に、追う相手を枠で示す", isOn: $showCandidate)
                Toggle("左右を反転", isOn: $gimbal.invertYaw)
                Toggle("上下を反転", isOn: $gimbal.invertPitch)
            }
            if gimbal.hasLog || gimbal.hasPreviousLog {
                ShareLink("受信ログを共有", item: gimbal.logText)
            }
        } header: { Text("Osmo Mobile 7P") } footer: {
            Text("DJI Mimoを終了してから接続してください。追尾中は多機能モジュールの追尾をオフにします。両方が動くと首振りがぶつかります。")
        }
    }

    @ViewBuilder private var learning: some View {
        switch gimbal.learnStep {
        case .none:
            Button(gimbal.mapping == nil ? "ホイールを覚えさせる" : "ホイールを覚え直す") { gimbal.learn() }
            Button(gimbal.button == nil ? "ホイールの押し込みを覚えさせる" : "押し込みを覚え直す") { gimbal.learnButton() }
            Button(gimbal.learnedTrigger == nil ? "引き金を覚えさせる（反応しないとき）" : "引き金を覚え直す") { gimbal.learnButton(trigger: true) }
        case .press: Text("1秒おきに押してください（5回以上）").foregroundStyle(.orange)
        case .idle: Text("何も触らずに待ってください…").foregroundStyle(.orange)
        case .tele: Text("ホイールを望遠側へ回し続けてください").foregroundStyle(.orange)
        case .pause: Text("いったん手を離してください…").foregroundStyle(.orange)
        case .wide: Text("ホイールを広角側へ回し続けてください").foregroundStyle(.orange)
        }
        if let result = gimbal.learnResult { Text(result).font(.footnote) }
    }

    private var statusText: String {
        switch gimbal.status {
        case .off: return "未接続"
        case .searching: return "探しています"
        case .connecting: return "接続しています"
        case .connected: return "\(gimbal.name) に接続済み"
        case .failed(let reason): return reason
        }
    }

    private func load(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            camera.renderer.setLUT(try CubeLUT(text: String(contentsOf: url, encoding: .utf8)))
            lutName = url.deletingPathExtension().lastPathComponent
            lutError = nil
            assist.lut = true
        } catch {
            lutError = "このLUTは読み込めません。3D LUTの.cubeファイルを選んでください"
        }
    }
}
