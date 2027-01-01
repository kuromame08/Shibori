import SwiftUI

enum Dial: String, CaseIterable, Identifiable {
    case aperture = "絞り", shutter = "シャッター", iso = "ISO", bias = "露出補正", white = "色温度", tint = "色かぶり", focus = "ピント"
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
            camera.onTrack = { gimbal.aim($0, zoom: $1) }
            gimbal.onWheel = { camera.zoomStep($0) }
            gimbal.onZoomDrive = { camera.zoomDrive($0) }
            gimbal.onRecordButton = { camera.toggleRecording() }
            gimbal.onTrigger = {
                guard gimbal.canSend else { return }
                gimbal.trackingEnabled.toggle()
                // 引き金で始めたときは画面中央の被写体を追う
                if gimbal.trackingEnabled { camera.track(at: CGPoint(x: 0.5, y: 0.5)) }
            }
        }
        .onChange(of: assist) { _, v in camera.renderer.assist = v }
        .onChange(of: gimbal.trackingEnabled) { _, on in if !on { camera.stopTracking() } }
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
                camera.stop()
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
            if let focusMark, camera.trackBox == nil {
                RoundedRectangle(cornerRadius: 4).stroke(Color.amber, lineWidth: 1.5)
                    .frame(width: 70, height: 70).position(focusMark)
            }
        }
    }

    // MARK: 配置

    private var landscape: some View {
        HStack(spacing: 0) {
            VStack(spacing: 14) { lensButtons }.padding(.leading, 12)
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
            HStack(spacing: 12) { lensButtons; Spacer(); zoomButton(-1)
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

    private var lensButtons: some View {
        ForEach(Lens.all) { l in
            Button { camera.select(l) } label: {
                Text(l.name).font(.system(size: 13, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.55), in: Circle())
                    .foregroundStyle(l == camera.lens ? Color.amber : .white)
            }
            .disabled(camera.isRecording)
            .accessibilityLabel("レンズ \(l.name)")
        }
    }

    private func zoomButton(_ direction: Int) -> some View {
        HoldButton(title: direction > 0 ? "T" : "W", label: direction > 0 ? "望遠側へズーム" : "広角側へズーム") {
            camera.zoomDrive($0 ? direction : 0)
        }
    }

    private var toolButtons: some View {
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
                            Text(d.rawValue).font(.system(size: 10)).foregroundStyle(.white.opacity(0.7))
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
        case .aperture: return camera.locks.contains(.aperture)
        case .shutter: return camera.locks.contains(.shutter)
        case .iso: return camera.locks.contains(.iso)
        case .bias: return camera.bias != 0
        case .white: return camera.kelvin != nil
        case .tint: return camera.kelvin != nil && camera.tint != 0
        case .focus: return camera.focusLocked
        }
    }

    private func text(_ d: Dial) -> String {
        let r = camera.readout
        switch d {
        case .aperture: return String(format: "f/%.2f", r.aperture)
        case .shutter:
            if let a = camera.shutterAngle { return String(format: "%g°", a) }
            return r.seconds > 0 ? "1/\(Int((1 / r.seconds).rounded()))" : "–"
        case .iso: return "\(Int(r.iso.rounded()))"
        case .bias: return String(format: "%+.1f", camera.bias)
        case .white: return camera.kelvin.map { "\(Int($0))K" } ?? "オート"
        case .tint: return "\(Int(camera.tint))"
        case .focus: return camera.focusLocked ? String(format: "%.2f", r.focus) : "オート"
        }
    }

    @ViewBuilder private var dialPanel: some View {
        if let dial {
            if dial == .aperture && !camera.readout.variableAperture {
                Text("絞りを動かせるのは1×レンズだけです").font(.footnote).padding(10)
                    .background(.black.opacity(0.6), in: Capsule())
            } else {
                HStack(spacing: 12) {
                    ruler(dial)
                    Button("オート") { reset(dial) }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(manual(dial) ? Color.amber : .white.opacity(0.5))
                        .frame(minWidth: 52, minHeight: 44)
                }
                .padding(.horizontal, 12)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func values(_ d: Dial) -> [Double] {
        switch d {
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
        case .aperture: return r.aperture
        case .shutter: return speedInAngle ? (camera.shutterAngle ?? r.seconds * camera.settings.rate.fps * 360) : r.seconds
        case .iso: return r.iso
        case .bias: return camera.bias
        case .white: return camera.kelvin ?? 5600
        case .tint: return camera.tint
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
        case .aperture: camera.setExposure(.aperture, v)
        case .shutter:
            if speedInAngle { camera.setExposure(.shutter, Scale.seconds(angle: v, fps: camera.settings.rate.fps), angle: v) }
            else { camera.setExposure(.shutter, v) }
        case .iso: camera.setExposure(.iso, v)
        case .bias: camera.setBias(v)
        case .white: camera.setWhiteBalance(v, tint: camera.tint)
        case .tint: camera.setWhiteBalance(camera.kelvin ?? 5600, tint: v)
        case .focus: camera.setFocus(v)
        }
    }

    private func reset(_ d: Dial) {
        switch d {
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
