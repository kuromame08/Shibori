import SwiftUI

enum Dial: String, CaseIterable, Identifiable {
    case lens = "レンズ", aperture = "絞り", shutter = "シャッター", iso = "ISO", bias = "露出補正", white = "色温度", tint = "色かぶり", focus = "ピント"
    var id: String { rawValue }
}

struct Guides: Equatable {
    var thirds = true, center = false
    var frame: Double?
    static let frames: [(String, Double?)] = [("なし", nil), ("9:16", 9.0 / 16), ("4:5", 0.8), ("1:1", 1), ("4:3", 4.0 / 3),
                                              ("1.85:1", 1.85), ("2:1", 2), ("2.39:1", 2.39)]
}

struct CameraScreen: View {
    @ObservedObject var camera: Camera
    @ObservedObject var gimbal: Gimbal
    @Environment(\.scenePhase) private var phase
    @State private var dial: Dial?
    @State private var assist = PreviewRenderer.Assist()
    @State private var guides = Guides()
    @State private var aspect: CGFloat = 16 / 9
    @State private var showHUD = true
    @State private var showSettings = false
    @State private var pinchStart: Double?
    @State private var focusMark: CGPoint?
    @State private var speedInAngle = true
    @AppStorage("lensCycle") private var lensCycle = CameraScreen.defaultCycle
    @AppStorage("showCandidate") private var showCandidate = true
    @State private var cycleTarget: String?
    @State private var flash = false
    @State private var cycleShown: Date?

    var body: some View {
        GeometryReader { geo in
            let video = fit(geo.size)
            ZStack {
                PreviewView(camera: camera)
                    .gesture(touch(video))
                    .simultaneousGesture(pinch)
                guideOverlay(video).allowsHitTesting(false)
                if showHUD {
                    if geo.size.width > geo.size.height { landscape } else { portrait }
                } else if camera.isRecording {
                    VStack { timecode; Spacer() }.padding(.top, 8)
                }
                if gimbal.trackingEnabled {
                    Text(camera.trackNote.isEmpty ? "追う相手をタップしてください" : camera.trackNote)
                        .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule()).foregroundStyle(.green)
                        .frame(maxHeight: .infinity, alignment: .top).padding(.top, 64)
                        .allowsHitTesting(false)
                }
                if flash { Color.white.opacity(0.6).allowsHitTesting(false) }
                if let cycleTarget { cycleBar(cycleTarget).frame(maxHeight: .infinity, alignment: .top).padding(.top, 100) }
                if let text = camera.message { toast(text) }
            }
        }
        .background(.black)
        .ignoresSafeArea(.container, edges: .bottom)
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera, gimbal: gimbal, assist: $assist, guides: $guides, speedInAngle: $speedInAngle)
        }
        .onAppear {
            camera.renderer.assist = assist
            camera.renderer.onAspect = { aspect = $0 }
            camera.onTrack = { gimbal.aim($0, fov: $1, captured: $2) }
            camera.onLog = { gimbal.note($0) }
            gimbal.onWheel = { camera.zoomStep($0) }
            gimbal.onZoomDrive = { camera.zoomDrive($0) }
            gimbal.onPress = { cycleLens() }
            gimbal.onRecordButton = { camera.pressRecordButton($0 ? .gimbalTwice : .gimbalOnce) }
            gimbal.onTrigger = {
                guard gimbal.canSend else { return }
                gimbal.trackingEnabled.toggle()
                // 引き金で始めたときは、追う相手を自動で選ぶ
                if gimbal.trackingEnabled { camera.trackAutomatically() }
            }
        }
        .onChange(of: assist) { _, v in camera.renderer.assist = v }
        .onChange(of: showsCandidate, initial: true) { _, on in camera.previewCandidate(on) }
        .onChange(of: gimbal.measuring) { _, on in if !on { camera.stopTracking() } }
        .onChange(of: gimbal.trackingEnabled) { _, on in if !on { camera.stopTracking() } }
        .onChange(of: camera.warmNote) { _, text in gimbal.note(text.replacingOccurrences(of: "\n", with: " / ")) }
        .onChange(of: camera.trackNote) { old, now in
            // 数字だけの変化は記録しない
            if now.prefix(5) != old.prefix(5) { gimbal.note("追尾状態 " + now) }
        }
        .onChange(of: gimbal.notice) { _, text in
            if let text { camera.message = text; gimbal.notice = nil }
        }
        .onChange(of: phase, initial: true) { _, now in
            if now == .active {
                camera.start()
                UIApplication.shared.isIdleTimerDisabled = true
            } else if now == .background {
                gimbal.halt()
                // 録画中にアプリを離れても、ファイルを閉じ終えるまで動かす
                let task = UIApplication.shared.beginBackgroundTask()
                camera.stop()
                gimbal.saveLog()
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) { UIApplication.shared.endBackgroundTask(task) }
            }
        }
        .sensoryFeedback(.impact, trigger: camera.isRecording)
    }

    // MARK: 映像の上の操作

    private func fit(_ size: CGSize) -> CGRect {
        let h = min(size.width / aspect, size.height)
        let w = h * aspect
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// タップ=ピント（追尾オンなら被写体の指定）、上下スワイプ=表示の切り替え
    private func touch(_ video: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0).onEnded { g in
            if abs(g.translation.height) > 60, abs(g.translation.height) > abs(g.translation.width) {
                withAnimation { showHUD = g.translation.height < 0 }
                return
            }
            guard hypot(g.translation.width, g.translation.height) < 10, video.contains(g.location) else { return }
            let p = CGPoint(x: (g.location.x - video.minX) / video.width, y: (g.location.y - video.minY) / video.height)
            if gimbal.trackingEnabled { camera.track(at: p) }
            if camera.focusLocked {
                if !gimbal.trackingEnabled { camera.message = "ピントはロック中です" }
                return
            }
            camera.focus(at: p)
            focusMark = g.location
            let mark = g.location
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if focusMark == mark { focusMark = nil } }
        }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { g in
                let from = pinchStart ?? camera.readout.zoom
                if pinchStart == nil { pinchStart = from }
                camera.setZoom(from * g.magnification)
            }
            .onEnded { _ in pinchStart = nil }
    }

    private func guideOverlay(_ v: CGRect) -> some View {
        ZStack {
            Path { p in
                if guides.thirds {
                    for i in 1...2 {
                        let x = v.minX + v.width * CGFloat(i) / 3, y = v.minY + v.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: v.minY)); p.addLine(to: CGPoint(x: x, y: v.maxY))
                        p.move(to: CGPoint(x: v.minX, y: y)); p.addLine(to: CGPoint(x: v.maxX, y: y))
                    }
                }
                if guides.center {
                    p.move(to: CGPoint(x: v.midX - 14, y: v.midY)); p.addLine(to: CGPoint(x: v.midX + 14, y: v.midY))
                    p.move(to: CGPoint(x: v.midX, y: v.midY - 14)); p.addLine(to: CGPoint(x: v.midX, y: v.midY + 14))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 1)
            if let ratio = guides.frame {
                let h = min(v.width / ratio, v.height)
                Rectangle().stroke(.white, lineWidth: 1.5)
                    .frame(width: h * ratio, height: h).position(x: v.midX, y: v.midY)
            }
            if let b = camera.trackBox {
                RoundedRectangle(cornerRadius: 6).stroke(.green, lineWidth: 2)
                    .frame(width: b.width * v.width, height: b.height * v.height)
                    .position(x: v.minX + b.midX * v.width, y: v.minY + b.midY * v.height)
            }
            if let b = camera.candidateBox, camera.trackBox == nil, showsCandidate {
                RoundedRectangle(cornerRadius: 6).stroke(Color(white: 0.8).opacity(0.55), lineWidth: 1.5)
                    .frame(width: b.width * v.width, height: b.height * v.height)
                    .position(x: v.minX + b.midX * v.width, y: v.minY + b.midY * v.height)
                    .animation(.linear(duration: 0.2), value: b)
            }
            if let focusMark, camera.trackBox == nil {
                RoundedRectangle(cornerRadius: 4).stroke(Color.amber, lineWidth: 1.5)
                    .frame(width: 70, height: 70).position(focusMark)
            }
        }
    }

    /// 引き金を引ける状態で、まだ追っていないときだけ予告を出す
    private var showsCandidate: Bool { showCandidate && gimbal.canSend && !gimbal.trackingEnabled && !gimbal.measuring }

    // MARK: 配置

    private var landscape: some View {
        HStack(spacing: 0) {
            VStack(spacing: 8) {
                topBar
                Spacer()
                dialPanel
                valueBar
            }
            .padding(.horizontal, 12)
            VStack(spacing: 14) {
                zoomButton(1)
                Text(String(format: "%.1f×", camera.readout.zoom)).font(.caption.monospacedDigit())
                zoomButton(-1)
                IrisButton(aperture: camera.readout.aperture, recording: camera.isRecording) { camera.toggleRecording() }
                toolButtons
            }
            .padding(.trailing, 12)
        }
        .padding(.vertical, 10)
    }

    private var portrait: some View {
        VStack(spacing: 10) {
            topBar
            Spacer()
            HStack(spacing: 12) { Spacer(); zoomButton(-1)
                Text(String(format: "%.1f×", camera.readout.zoom)).font(.caption.monospacedDigit())
                zoomButton(1) }
            dialPanel
            valueBar
            HStack { Spacer(); IrisButton(aperture: camera.readout.aperture, recording: camera.isRecording) { camera.toggleRecording() }; Spacer() }
                .overlay(alignment: .trailing) { toolButtons }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 26)
    }

    private var topBar: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(camera.settings.resolution.rawValue)  \(camera.settings.rate.label)fps").font(.caption.bold())
                Text("\(camera.settings.codec.short)  \(camera.settings.color.rawValue)").font(.caption2)
                Text("空き \(camera.freeBytes / 1_000_000_000) GB").font(.caption2)
            }
            Spacer()
            timecode
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Histogram(bins: camera.histogram)
                AudioMeter(levels: camera.readout.levels)
            }
        }
        .shadow(color: .black, radius: 2)
    }

    private var timecode: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 15)) { context in
            Text(code(at: context.date))
                .font(.system(size: 24, weight: .medium).monospacedDigit())
                .foregroundStyle(camera.isRecording ? .red : .white)
        }
    }

    private func code(at now: Date) -> String {
        let t = max(0, camera.recordStart.map { now.timeIntervalSince($0) } ?? 0)
        let s = Int(t)
        let frame = Int((t - Double(s)) * camera.settings.rate.fps)
        return String(format: "%02d:%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60, frame)
    }

    /// 上段は倍率、下段はレンズ。fの付いたレンズは絞りを動かせる。
    private var lensPanel: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach([1.0, 2, 4, 8, 15].filter { camera.lens.zoom * $0 <= camera.ranges.maxZoom + 0.01 }, id: \.self) { z in
                        let on = abs(camera.readout.zoom / (camera.lens.zoom * z) - 1) < 0.03
                        Button { camera.zoom(to: camera.lens.zoom * z) } label: {
                            Text(String(format: "%g×", z)).font(.system(size: 17, weight: .bold))
                                .frame(width: 54, height: 44)
                                .background(on ? Color.blue : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(Color.white)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) { ForEach(Lens.all) { lensChoice($0) } }
            }
        }
        .padding(8)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 設定で選んだレンズを順番に切り替える。
    private func cycleLens() {
        // ジンバルからの呼び出しでは @AppStorage が古い値のことがあるので、保存先を直接読む
        let list = Self.rotation(UserDefaults.standard.string(forKey: "lensCycle") ?? Self.defaultCycle)
        guard let name = Rotation.next(after: camera.lens.name, in: list), let next = Lens.all.first(where: { $0.name == name }) else {
            camera.message = "設定で、切り替えるレンズを2つ以上選んでください"
            return
        }
        camera.select(next)
        withAnimation { cycleTarget = name }
        let stamp = Date()
        cycleShown = stamp
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if cycleShown == stamp { withAnimation { cycleTarget = nil } } }
    }

    static let defaultCycle = "13mm,24mm,100mm"
    private static func rotation(_ text: String) -> [String] {
        let chosen = text.split(separator: ",").map(String.init)
        return Lens.all.map(\.name).filter { chosen.contains($0) }
    }

    /// 押し込みで切り替えたとき、どのレンズを回っているかを少しの間だけ見せる。
    private func cycleBar(_ target: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 13))
            ForEach(Self.rotation(lensCycle), id: \.self) { name in
                Text(name).font(.system(size: 15, weight: .bold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(name == target ? Color.blue : Color.clear, in: Capsule())
            }
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.black.opacity(0.7), in: Capsule())
        .allowsHitTesting(false)
    }

    private func lensChoice(_ l: Lens) -> some View {
        let on = l == camera.lens
        let order = Self.rotation(lensCycle).firstIndex(of: l.name)
        return Button { camera.select(l) } label: {
            VStack(spacing: 3) {
                HStack(alignment: .bottom, spacing: 1) {
                    Image(systemName: l.isFront ? "person.crop.square" : "camera.aperture").font(.system(size: 19))
                    if l.hasIris { Text("f").font(.system(size: 13, weight: .bold).italic()) }
                }
                Text(l.name).font(.system(size: 12, weight: .semibold))
            }
            .frame(width: 60, height: 52)
            .background(on ? Color.blue : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(Color.white)
            .overlay(alignment: .topTrailing) {
                // ホイール押し込みで回る順番
                if let order {
                    Text("\(order + 1)").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.black)
                        .frame(width: 16, height: 16).background(Color.amber, in: Circle())
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("レンズ \(l.name)" + (order.map { "、切り替え順 \($0 + 1)番目" } ?? ""))
    }

    private func zoomButton(_ direction: Int) -> some View {
        HoldButton(title: direction > 0 ? "T" : "W", label: direction > 0 ? "望遠側へズーム" : "広角側へズーム") {
            camera.zoomDrive($0 ? direction : 0)
        }
    }

    private func lockButton(_ name: String, locked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: locked ? "lock.fill" : "lock.open").font(.system(size: 16))
                Text(name).font(.system(size: 9, weight: .semibold))
            }
            .frame(width: 42, height: 42)
            .background(locked ? Color.amber : Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(locked ? Color.black : Color.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(locked ? "\(name)のロックを解除" : "\(name)をロック")
    }

    private var toolButtons: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                lockButton("露出", locked: camera.exposureHeld) { camera.holdExposure(!camera.exposureHeld) }
                lockButton("ピント", locked: camera.focusLocked) { camera.setFocus(camera.focusLocked ? nil : camera.readout.focus) }
                Button {
                    camera.takePhoto()
                    flash = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { withAnimation(.easeOut(duration: 0.25)) { flash = false } }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "camera.fill").font(.system(size: 16))
                        Text("写真").font(.system(size: 9, weight: .semibold))
                    }
                    .frame(width: 42, height: 42)
                    .background(Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(Color.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("写真を撮る")
            }
            menuButtons
        }
    }

    private var menuButtons: some View {
        HStack(spacing: 6) {
            Button {
                if gimbal.canSend { gimbal.trackingEnabled.toggle() }
                else { camera.message = "追尾を使うには、設定からジンバルを接続してください" }
            } label: {
                Image(systemName: "viewfinder").frame(width: 40, height: 44)
                    .foregroundStyle(gimbal.trackingEnabled ? .green : .white)
            }
            .accessibilityLabel("追尾")
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").frame(width: 40, height: 44).foregroundStyle(.white)
            }
            .accessibilityLabel("設定")
        }
        .font(.system(size: 19))
    }

    // MARK: 値の表示と目盛り

    private var valueBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Dial.allCases) { d in
                    Button { withAnimation(.snappy) { dial = dial == d ? nil : d } } label: {
                        VStack(spacing: 1) {
                            HStack(spacing: 3) {
                                Text(d.rawValue).font(.system(size: 10)).foregroundStyle(.white.opacity(0.7))
                                if d != .bias && d != .lens && !manual(d) {
                                    Text("A").font(.system(size: 9, weight: .bold)).padding(.horizontal, 3)
                                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 3))
                                }
                            }
                            Text(text(d)).font(.system(size: 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(manual(d) ? Color.amber : .white)
                        }
                        .frame(minWidth: 62, minHeight: 44)
                        .background(dial == d ? Color.white.opacity(0.22) : Color.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func manual(_ d: Dial) -> Bool {
        switch d {
        case .lens: return false
        case .aperture: return camera.locks.contains(.aperture)
        case .shutter: return camera.locks.contains(.shutter)
        case .iso: return camera.locks.contains(.iso)
        case .bias: return camera.bias != 0
        case .white: return camera.kelvin != nil
        case .tint: return camera.kelvin != nil
        case .focus: return camera.focusLocked
        }
    }

    private func text(_ d: Dial) -> String {
        let r = camera.readout
        switch d {
        case .lens: return camera.lens.isFront ? "フロント" : "\(Int((camera.lens.millimeters * r.zoom).rounded()))mm"
        case .aperture: return String(format: "f/%.2f", r.aperture)
        case .shutter:
            if let a = camera.shutterAngle { return String(format: "%g°", a) }
            return r.seconds > 0 ? "1/\(Int((1 / r.seconds).rounded()))" : "–"
        case .iso: return "\(Int(r.iso.rounded()))"
        case .bias: return String(format: "%+.1f", camera.bias)
        case .white: return "\(Int(camera.kelvin ?? r.kelvin))K"
        case .tint: return "\(Int(camera.kelvin == nil ? r.tint : camera.tint))"
        case .focus: return String(format: "%.2f", r.focus)
        }
    }

    @ViewBuilder private var dialPanel: some View {
        if let dial {
            if dial == .lens {
                lensPanel
            } else if dial == .aperture && !camera.readout.variableAperture {
                Text("絞りを動かせるのは24mmと48mmだけです").font(.footnote).padding(10)
                    .background(.black.opacity(0.6), in: Capsule())
            } else {
                HStack(spacing: 12) {
                    ruler(dial)
                    autoButton(dial)
                }
                .padding(.horizontal, 12)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    /// 青=自動。押すと今の値で固定し、もう一度押すと自動に戻る。
    private func autoButton(_ d: Dial) -> some View {
        let isAuto = d != .bias && !manual(d)
        return Button { isAuto ? lock(d) : reset(d) } label: {
            Text(d == .bias ? "リセット" : "自動")
                .font(.system(size: 14, weight: .bold))
                .frame(minWidth: 60, minHeight: 44)
                .background(isAuto ? Color.blue : Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(Color.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(d == .bias ? "露出補正をリセット" : isAuto ? "\(d.rawValue)を今の値で固定" : "\(d.rawValue)を自動に戻す")
    }

    private func lock(_ d: Dial) {
        let r = camera.readout
        switch d {
        case .lens: break
        case .aperture: camera.setExposure(.aperture, r.aperture)
        case .shutter: camera.setExposure(.shutter, r.seconds)
        case .iso: camera.setExposure(.iso, r.iso)
        case .bias: break
        case .white, .tint: camera.setWhiteBalance(r.kelvin, tint: r.tint)
        case .focus: camera.setFocus(r.focus)
        }
    }

    private func values(_ d: Dial) -> [Double] {
        switch d {
        case .lens: return []
        case .aperture: return camera.ranges.apertures
        case .shutter:
            if speedInAngle { return Scale.angles }
            let speeds: [Double] = [8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400, 320, 250,
                                    200, 160, 125, 120, 100, 80, 60, 50, 48, 40, 30, 25, 24]
            return speeds.map { 1 / $0 }.filter { $0 >= camera.ranges.minSeconds && $0 <= camera.ranges.maxSeconds + 1e-6 }
        case .iso: return camera.ranges.isos
        case .bias: return (-9...9).map { Double($0) / 3 }
        case .white: return stride(from: 2500.0, through: 10000, by: 100).map { $0 }
        case .tint: return (-50...50).map { Double($0) }
        case .focus: return (0...100).map { Double($0) / 100 }
        }
    }

    private func current(_ d: Dial) -> Double {
        let r = camera.readout
        switch d {
        case .lens: return 1
        case .aperture: return r.aperture
        case .shutter: return speedInAngle ? (camera.shutterAngle ?? r.seconds * camera.settings.rate.fps * 360) : r.seconds
        case .iso: return r.iso
        case .bias: return camera.bias
        case .white: return camera.kelvin ?? r.kelvin
        case .tint: return camera.kelvin == nil ? r.tint : camera.tint
        case .focus: return r.focus
        }
    }

    private func ruler(_ d: Dial) -> some View {
        let list = values(d)
        return Ruler(count: max(list.count, 1), index: Scale.nearest(current(d), in: list), major: { i in
            guard list.indices.contains(i) else { return false }
            switch d {
            case .aperture: return camera.ranges.majorApertures.contains { abs($0 - list[i]) < 0.01 }
            case .shutter: return speedInAngle ? [45, 90, 180, 270, 360].contains(list[i]) : i % 3 == 0
            case .iso, .bias: return i % 3 == 0
            default: return i % 10 == 0
            }
        }, onChange: { i in if list.indices.contains(i) { set(d, list[i]) } })
    }

    private func set(_ d: Dial, _ v: Double) {
        switch d {
        case .lens: break
        case .aperture: camera.setExposure(.aperture, v)
        case .shutter:
            if speedInAngle { camera.setExposure(.shutter, Scale.seconds(angle: v, fps: camera.settings.rate.fps), angle: v) }
            else { camera.setExposure(.shutter, v) }
        case .iso: camera.setExposure(.iso, v)
        case .bias: camera.setBias(v)
        case .white: camera.setWhiteBalance(v, tint: camera.kelvin == nil ? camera.readout.tint : camera.tint)
        case .tint: camera.setWhiteBalance(camera.kelvin ?? camera.readout.kelvin, tint: v)
        case .focus: camera.setFocus(v)
        }
    }

    private func reset(_ d: Dial) {
        switch d {
        case .lens: break
        case .aperture: camera.setExposure(.aperture, nil)
        case .shutter: camera.setExposure(.shutter, nil)
        case .iso: camera.setExposure(.iso, nil)
        case .bias: camera.setBias(0)
        case .white, .tint: camera.setWhiteBalance(nil, tint: 0)
        case .focus: camera.setFocus(nil)
        }
    }

    private func toast(_ text: String) -> some View {
        Text(text).font(.footnote).multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: 420)
            .onTapGesture { camera.message = nil }
            .task(id: text) {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { camera.message = nil }
            }
    }
}
