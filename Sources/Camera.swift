import AVFoundation
import AVKit
import Photos
import UIKit
import Vision

// MARK: - 設定

enum Codec: String, CaseIterable, Codable, Identifiable {
    case proRes422HQ = "ProRes 422 HQ", proRes422 = "ProRes 422", proRes422LT = "ProRes 422 LT"
    case proResProxy = "ProRes Proxy", hevc = "HEVC (H.265)", h264 = "H.264"
    var id: String { rawValue }
    var isProRes: Bool { self != .hevc && self != .h264 }
    var short: String { rawValue.replacingOccurrences(of: " (H.265)", with: "") }
    var type: AVVideoCodecType {
        switch self {
        case .proRes422HQ: return .proRes422HQ
        case .proRes422: return .proRes422
        case .proRes422LT: return .proRes422LT
        case .proResProxy: return .proRes422Proxy
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }
}

enum Resolution: String, CaseIterable, Codable, Identifiable {
    case uhd = "4K", hd = "1080p", hd720 = "720p"
    var id: String { rawValue }
    var width: Int32 { self == .uhd ? 3840 : self == .hd ? 1920 : 1280 }
    var height: Int32 { self == .uhd ? 2160 : self == .hd ? 1080 : 720 }
}

enum FrameRate: Int, CaseIterable, Codable, Identifiable {
    case f23976 = 23976, f24 = 24000, f25 = 25000, f2997 = 29970, f30 = 30000, f48 = 48000
    case f50 = 50000, f5994 = 59940, f60 = 60000, f100 = 100000, f120 = 120000
    var id: Int { rawValue }
    var fps: Double { Double(rawValue) / 1000 }
    var label: String { rawValue % 1000 == 0 ? "\(rawValue / 1000)" : String(format: "%.2f", fps) }
    var duration: CMTime {
        switch self {
        case .f23976: return CMTime(value: 1001, timescale: 24000)
        case .f2997: return CMTime(value: 1001, timescale: 30000)
        case .f5994: return CMTime(value: 1001, timescale: 60000)
        default: return CMTime(value: 1, timescale: CMTimeScale(rawValue / 1000))
        }
    }
}

enum ColorMode: String, CaseIterable, Codable, Identifiable {
    case rec709 = "Rec.709", p3 = "P3 D65", hlg = "HLG (HDR)", log = "Apple Log", log2 = "Apple Log 2"
    var id: String { rawValue }
    var isLog: Bool { self == .log || self == .log2 }
    var needs10bit: Bool { isLog || self == .hlg }
    var space: AVCaptureColorSpace {
        switch self {
        case .rec709: return .sRGB
        case .p3: return .P3_D65
        case .hlg: return .HLG_BT2020
        case .log: return .appleLog
        case .log2: return .appleLog2
        }
    }
}

enum Stabilization: String, CaseIterable, Codable, Identifiable {
    case off = "オフ", standard = "標準", cinematic = "シネマティック", extreme = "最大"
    var id: String { rawValue }
    var mode: AVCaptureVideoStabilizationMode {
        switch self {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .extreme: return .cinematicExtended
        }
    }
}

struct RecordSettings: Codable, Equatable {
    var codec: Codec = .hevc
    var resolution: Resolution = .uhd
    var rate: FrameRate = .f24
    var color: ColorMode = .rec709
    var stabilization: Stabilization = .off   // ジンバル使用が前提なので初期値はオフ
}

struct Lens: Identifiable, Equatable {
    let name: String
    let type: AVCaptureDevice.DeviceType
    var position: AVCaptureDevice.Position = .back
    /// 倍率1のときの焦点距離（35mm換算のおよその値）
    let millimeters: Double
    /// このレンズを選んだときの倍率。48mmと200mmは中央部分を使う。
    var zoom = 1.0
    var hasIris = false
    var id: String { name }
    var isFront: Bool { position == .front }
    func sharesCamera(with other: Lens) -> Bool { type == other.type && position == other.position }

    static let all = [
        Lens(name: "フロント", type: .builtInWideAngleCamera, position: .front, millimeters: 20),
        Lens(name: "13mm", type: .builtInUltraWideCamera, millimeters: 13),
        Lens(name: "24mm", type: .builtInWideAngleCamera, millimeters: 24, hasIris: true),
        Lens(name: "48mm", type: .builtInWideAngleCamera, millimeters: 24, zoom: 2, hasIris: true),
        Lens(name: "100mm", type: .builtInTelephotoCamera, millimeters: 100),
        Lens(name: "200mm", type: .builtInTelephotoCamera, millimeters: 100, zoom: 2)
    ]
    static let standard = all[2]
}

/// 画面に出す現在値。1秒に10回更新する。
struct Readout: Equatable {
    var aperture = 0.0, seconds = 0.02, iso = 100.0, focus = 0.5, zoom = 1.0
    var kelvin = 5600.0, tint = 0.0
    var variableAperture = false
    var levels: [Float] = []
}

struct Ranges: Equatable {
    var apertures: [Double] = []
    var majorApertures: [Double] = []
    var isos: [Double] = [100]
    var minSeconds = 1.0 / 8000, maxSeconds = 1.0 / 24
    var maxZoom = 1.0
}

// MARK: - カメラ

final class Camera: NSObject, ObservableObject {
    @Published private(set) var settings = RecordSettings()
    @Published private(set) var lens = Lens.standard
    @Published private(set) var readout = Readout()
    @Published private(set) var ranges = Ranges()
    @Published private(set) var locks: Set<ExposureParam> = []
    @Published private(set) var shutterAngle: Double?
    @Published private(set) var bias = 0.0
    @Published private(set) var kelvin: Double?
    @Published private(set) var tint = 0.0
    @Published private(set) var focusLocked = false
    /// 絞り・シャッター・ISOを今の明るさのまま止めている
    @Published private(set) var exposureHeld = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordStart: Date?
    @Published private(set) var histogram: [Float] = []
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var trackNote = ""
    @Published private(set) var trackBox: CGRect?   // 左上原点、0...1
    @Published var message: String?

    let renderer: PreviewRenderer
    /// 追尾中のずれ（右・上が正）。nilなら見失いか停止。
    var onTrack: ((CGPoint?, Double) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "camera.session")
    private let frameQueue = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private let audio = AVCaptureAudioDataOutput()
    private let frames = AVCaptureVideoDataOutput()

    // 以下は queue だけで使う
    private var input: AVCaptureDeviceInput?
    private var device: AVCaptureDevice? { input?.device }
    private var active = RecordSettings()
    private var wanted: [ExposureParam: Double] = [:]
    private var recency: [ExposureParam] = []
    private var angle: Double?
    private var configured = false
    private var recording = false
    private var previewAngle: CGFloat = 0
    private var coordinator: AVCaptureDevice.RotationCoordinator?   // フロントカメラだけで使う

    // 以下は frameQueue だけで使う
    private var frameCount = 0
    private var lastHistogram = 0
    private var analyzing = false
    private var recorder: Recorder?
    private var photoWanted = false
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .utility)
    private lazy var photoContext = CIContext()   // photoQueue だけで使う

    // 以下は trackQueue だけで使う
    private enum TrackStart { case point(CGPoint), automatic, center }
    private let trackQueue = DispatchQueue(label: "camera.track", qos: .userInitiated)
    private var tracker: VNTrackObjectRequest?
    private var sequence = VNSequenceRequestHandler()
    private var pending: TrackStart?
    private var template: TemplateTracker?
    private var visionMisses = 0
    private var frameTurn = 0
    private var person = false
    private var lastBox = CGRect.zero
    private var lastSeen = Date()
    private var isFront = false

    private var timer: Timer?
    private var lastToggle = Date.distantPast

    init(renderer: PreviewRenderer) {
        self.renderer = renderer
        super.init()
        if let data = UserDefaults.standard.data(forKey: "record"),
           let saved = try? JSONDecoder().decode(RecordSettings.self, from: data) {
            settings = saved
        }
    }

    // MARK: 開始と停止

    func start() {
        let initial = settings
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                self.report("カメラが許可されていません。設定アプリの「Shibori」で許可してください")
                return
            }
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            if !mic { self.report("マイクが許可されていないため、音声なしで録画します") }
            self.queue.async {
                if !self.configured { self.setup(initial, audio: mic) }
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.refresh() }
        updateFreeSpace()
    }

    func stop() {
        timer?.invalidate()
        queue.async {
            if self.recording { self.endRecording() }
            self.session.stopRunning()
        }
    }

    private func setup(_ initial: RecordSettings, audio: Bool) {
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if audio, let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic), session.canAddInput(micInput) {
            session.addInput(micInput)
        }
        if let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let cameraInput = try? AVCaptureDeviceInput(device: camera), session.canAddInput(cameraInput) {
            session.addInput(cameraInput)
            input = cameraInput
        }
        frames.alwaysDiscardsLateVideoFrames = true
        frames.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(frames) {
            session.addOutput(frames)
        }
        self.audio.setSampleBufferDelegate(self, queue: frameQueue)
        if audio, session.canAddOutput(self.audio) { session.addOutput(self.audio) }
        session.commitConfiguration()
        configured = input != nil
        NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { if self.recording { self.endRecording() } }
        }
        guard configured else { report("背面カメラを開けませんでした"); return }
        if !apply(initial) { _ = apply(RecordSettings()) }
    }

    private func report(_ text: String) { DispatchQueue.main.async { self.message = text } }

    // MARK: 収録形式

    func change(_ edit: (inout RecordSettings) -> Void) {
        guard !isRecording else { message = "録画中は変更できません"; return }
        var next = settings
        edit(&next)
        if next.codec == .h264, next.color != .rec709 { next.color = .rec709 }
        queue.async {
            guard self.configured else { return }
            let previous = self.active
            if !self.apply(next) {
                self.report("\(next.resolution.rawValue)・\(next.rate.label)fps・\(next.color.rawValue)・\(next.codec.short) の組み合わせは、このレンズでは使えません")
                _ = self.apply(previous)
            }
        }
    }

    private static let tenBit422 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    private static let tenBit420 = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
    private static let eightBit = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                   kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]

    private func format(for s: RecordSettings, on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let matches = device.formats.filter { f in
            let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard size.width == s.resolution.width, size.height == s.resolution.height else { return false }
            guard f.supportedColorSpaces.contains(s.color.space) else { return false }
            guard f.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= s.rate.fps + 0.01 && $0.maxFrameRate >= s.rate.fps - 0.01
            }) else { return false }
            let pixel = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            if s.codec.isProRes { return pixel == Self.tenBit422 }
            if s.color.needs10bit { return Self.tenBit420.contains(pixel) || pixel == Self.tenBit422 }
            return Self.eightBit.contains(pixel)
        }
        func score(_ f: AVCaptureDevice.Format) -> Double {
            var v = 0.0
            if f.minLensAperture < f.maxLensAperture { v += 100 }
            if f.isVideoStabilizationModeSupported(s.stabilization.mode) { v += 10 }
            // 必要以上に高速な形式は画質が落ちることがあるので避ける
            v -= (f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) / 100
            return v
        }
        return matches.max { score($0) < score($1) }
    }

    private func apply(_ s: RecordSettings) -> Bool {
        guard let device, let format = self.format(for: s, on: device) else { return false }
        do {
            try device.lockForConfiguration()
            let zoom = device.videoZoomFactor
            device.activeFormat = format
            device.activeColorSpace = s.color.space
            device.activeVideoMinFrameDuration = s.rate.duration
            device.activeVideoMaxFrameDuration = s.rate.duration
            device.isSubjectAreaChangeMonitoringEnabled = false
            device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        } catch {
            report("カメラを設定できませんでした: \(error.localizedDescription)")
            return false
        }
        if let connection = frames.connection(with: .video) {
            if connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode =
                    format.isVideoStabilizationModeSupported(s.stabilization.mode) ? s.stabilization.mode : .off
            }
        }
        // プレビュー処理が読める画素形式だけを選ぶ
        let readable = Self.tenBit420 + [Self.tenBit422] + Self.eightBit
        let available = frames.availableVideoPixelFormatTypes
        let ordered = s.color.needs10bit ? readable : Array(readable.reversed())
        if recording {
            // 録画の途中で画素形式が変わると書き込めないので、始めたときの形式を保つ
            guard let used = frames.videoSettings[kCVPixelBufferPixelFormatTypeKey as String] as? OSType, available.contains(used) else { return false }
        } else if let pixel = ordered.first(where: { available.contains($0) }) {
            frames.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixel]
        }
        guard frames.availableVideoCodecTypesForAssetWriter(writingTo: .mov).contains(s.codec.type) else { return false }
        rotateConnections()
        active = s
        renderer.setColor(s.color)

        var r = Ranges()
        let lo = Double(format.minLensAperture), hi = Double(format.maxLensAperture)
        if lo < hi {
            r.majorApertures = format.recommendedLensApertureStops.map { Double($0) }
            r.apertures = Scale.apertures(min: lo, max: hi, stops: r.majorApertures)
        }
        r.isos = Scale.isos(min: Double(format.minISO), max: Double(format.maxISO))
        r.minSeconds = format.minExposureDuration.seconds
        r.maxSeconds = min(format.maxExposureDuration.seconds, s.rate.duration.seconds)
        r.maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 30))

        if let angle { wanted[.shutter] = clampSeconds(Scale.seconds(angle: angle, fps: s.rate.fps), r) }
        if lo >= hi { wanted[.aperture] = nil }
        let ranges = r
        DispatchQueue.main.async {
            self.ranges = ranges
            self.settings = s
            if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: "record") }
        }
        reapplyExposure()
        return true
    }

    private func clampSeconds(_ v: Double, _ r: Ranges) -> Double { min(max(v, r.minSeconds), r.maxSeconds) }

    func select(_ next: Lens) {
        if next.sharesCamera(with: lens) {
            // 同じカメラの中での切り替えはズームだけなので、録画中でもできる
            lens = next
            zoom(to: next.zoom)
            return
        }
        // 追尾中なら、切り替えたあとに中央付近の相手を探し直す
        let resume = trackBox != nil && !next.isFront && !lens.isFront
        stopTracking()
        queue.async {
            guard self.configured, let old = self.input else { return }
            guard let camera = AVCaptureDevice.default(next.type, for: .video, position: next.position),
                  let added = try? AVCaptureDeviceInput(device: camera) else {
                self.report("\(next.name)のカメラが見つかりません"); return
            }
            if self.recording, self.format(for: self.active, on: camera) == nil {
                self.report("\(next.name)は今の収録形式に対応していないため、録画中は切り替えられません"); return
            }
            // 切り替え中の乱れた映像を録画に入れない
            self.frameQueue.sync { self.recorder?.paused = true }
            let oldCoordinator = self.coordinator
            let keptZoom = old.device.videoZoomFactor

            func swap(from a: AVCaptureDeviceInput, to b: AVCaptureDeviceInput) -> Bool {
                self.session.beginConfiguration()
                self.session.removeInput(a)
                let ok = self.session.canAddInput(b)
                self.session.addInput(ok ? b : a)
                self.session.commitConfiguration()
                self.input = ok ? b : a
                return ok
            }

            var ok = swap(from: old, to: added)
            if ok {
                self.coordinator = next.isFront ? AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: nil) : nil
                // レンズごとに範囲が違うため、手動設定は自動に戻す
                self.wanted = [:]
                self.recency = []
                self.angle = nil
                if !self.apply(self.active) {
                    if self.recording {
                        _ = swap(from: added, to: old)
                        self.coordinator = oldCoordinator
                        ok = false
                    } else {
                        var fallback = RecordSettings()
                        fallback.resolution = .hd
                        fallback.rate = .f30
                        self.report("\(next.name)では今の収録形式が使えないため、設定を変更しました")
                        if !self.apply(RecordSettings()) { _ = self.apply(fallback) }
                    }
                }
            }
            if !ok {
                _ = self.apply(self.active)
                self.report("\(next.name)に切り替えられませんでした")
            }
            let device = ok ? camera : old.device
            let factor = ok ? CGFloat(next.zoom) : keptZoom
            if (try? device.lockForConfiguration()) != nil {
                device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
                device.unlockForConfiguration()
            }
            let front = self.coordinator != nil
            self.trackQueue.async { self.isFront = front }
            self.frameQueue.asyncAfter(deadline: .now() + 0.15) { self.recorder?.paused = false }
            if resume, ok { self.trackQueue.asyncAfter(deadline: .now() + 0.5) { self.pending = .center } }
            guard ok else { return }
            DispatchQueue.main.async {
                self.lens = next
                self.shutterAngle = nil
                self.kelvin = nil
                self.focusLocked = false
                self.bias = 0
            }
        }
    }

    // MARK: 露出

    /// value が nil ならオートに戻す。
    func setExposure(_ param: ExposureParam, _ value: Double?, angle newAngle: Double? = nil) {
        queue.async {
            guard self.configured else { return }
            if param == .shutter {
                self.angle = value == nil ? nil : newAngle
                let shown = self.angle
                DispatchQueue.main.async { self.shutterAngle = shown }
            }
            self.wanted[param] = value
            self.recency.removeAll { $0 == param }
            if value != nil { self.recency.insert(param, at: 0) }
            self.solveAndApply(pinned: param)
        }
    }

    private func reapplyExposure() {
        guard let first = recency.first(where: { wanted[$0] != nil }) else {
            wanted = [:]
            commitExposure([], aperture: nil)
            return
        }
        solveAndApply(pinned: first)
    }

    private func value(_ p: ExposureParam, _ device: AVCaptureDevice) -> Double {
        let f = device.activeFormat
        switch p {
        case .aperture:
            return min(max(wanted[p] ?? Double(device.lensAperture), Double(f.minLensAperture)), Double(f.maxLensAperture))
        case .shutter:
            let longest = min(f.maxExposureDuration.seconds, active.rate.duration.seconds)
            return min(max(wanted[p] ?? device.exposureDuration.seconds, f.minExposureDuration.seconds), longest)
        case .iso:
            return min(max(wanted[p] ?? Double(device.iso), Double(f.minISO)), Double(f.maxISO))
        }
    }

    private func arguments(_ set: Set<ExposureParam>, _ device: AVCaptureDevice) -> (CMTime, Float) {
        let f = device.activeFormat
        var duration = AVCaptureDevice.autoExposureDuration
        if set.contains(.shutter) {
            duration = CMTime(seconds: value(.shutter, device), preferredTimescale: 1_000_000_000)
            duration = CMTimeMaximum(f.minExposureDuration, CMTimeMinimum(duration, f.maxExposureDuration))
        }
        let iso = set.contains(.iso) ? min(max(Float(value(.iso, device)), f.minISO), f.maxISO) : AVCaptureDevice.autoISO
        return (duration, iso)
    }

    /// 端末が受け付ける絞りの渡し方。対応しない組み合わせならnil。
    /// 確認せずに設定すると、捕捉できない例外でアプリが落ちる。
    private func acceptedAperture(_ set: Set<ExposureParam>, _ device: AVCaptureDevice) -> Float? {
        let f = device.activeFormat
        let variable = f.minLensAperture < f.maxLensAperture
        if set.contains(.aperture) && !variable { return nil }
        let (duration, iso) = arguments(set, device)
        let options: [Float]
        if set.contains(.aperture) {
            options = [min(max(Float(value(.aperture, device)), f.minLensAperture), f.maxLensAperture)]
        } else {
            options = variable ? [AVCaptureDevice.autoLensAperture] : [AVCaptureDevice.autoLensAperture, device.lensAperture]
        }
        return options.first { f.supportsExposureModeCustom(lensAperture: $0, duration: duration, iso: iso) }
    }

    private func solveAndApply(pinned: ExposureParam) {
        guard let device else { return }
        let desired = Set(wanted.keys)
        let solved = ExposureSolver.resolve(desired: desired, pinned: pinned, recency: recency) { set in
            set.isEmpty || self.acceptedAperture(set, device) != nil
        }
        let result = solved ?? []
        for p in ExposureParam.allCases {
            if result.contains(p) { wanted[p] = value(p, device) } else { wanted[p] = nil }
        }
        recency = recency.filter { result.contains($0) } + result.subtracting(recency)
        if !result.contains(.shutter) {
            angle = nil
            DispatchQueue.main.async { self.shutterAngle = nil }
        }
        commitExposure(result, aperture: result.isEmpty ? nil : acceptedAperture(result, device))
        if result != desired {
            let names: [ExposureParam: String] = [.aperture: "絞り", .shutter: "シャッター", .iso: "ISO"]
            let released = desired.subtracting(result).compactMap { names[$0] }
            let added = result.subtracting(desired).compactMap { names[$0] }
            var parts: [String] = []
            if !released.isEmpty { parts.append(released.joined(separator: "と") + "をオートに戻しました") }
            if !added.isEmpty { parts.append(added.joined(separator: "と") + "も固定しました") }
            report(parts.joined(separator: "。") + "（同時に使えない組み合わせのため）")
        }
    }

    private func commitExposure(_ set: Set<ExposureParam>, aperture: Float?) {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if set.isEmpty {
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            } else if let aperture {
                let (duration, iso) = arguments(set, device)
                device.setExposureModeCustom(lensAperture: aperture, duration: duration, iso: iso, completionHandler: nil)
            }
        } catch { report("露出を変更できませんでした") }
        DispatchQueue.main.async { self.locks = set; self.exposureHeld = false }
    }

    /// 露出をまとめて今の状態で止める。解除すると、止める前の設定に戻る。
    func holdExposure(_ on: Bool) {
        queue.async {
            guard on else { self.reapplyExposure(); return }
            guard let device = self.device, device.isExposureModeSupported(.locked) else {
                self.report("このレンズでは露出をロックできません"); return
            }
            do {
                try device.lockForConfiguration()
                device.exposureMode = .locked
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.exposureHeld = true }
            } catch { self.report("露出をロックできませんでした") }
        }
    }

    func setBias(_ v: Double) {
        bias = v
        configure { d in
            d.setExposureTargetBias(min(max(Float(v), d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
        }
    }

    private func configure(_ body: @escaping (AVCaptureDevice) -> Void) {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            body(device)
            device.unlockForConfiguration()
        }
    }

    // MARK: 色温度・ピント・ズーム

    func setWhiteBalance(_ k: Double?, tint t: Double) {
        kelvin = k
        tint = t
        configure { d in
            guard let k else {
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                return
            }
            guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            var g = d.deviceWhiteBalanceGains(
                for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(k), tint: Float(t)))
            let top = d.maxWhiteBalanceGain
            g.redGain = min(max(g.redGain, 1), top)
            g.greenGain = min(max(g.greenGain, 1), top)
            g.blueGain = min(max(g.blueGain, 1), top)
            d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
        }
    }

    func setFocus(_ position: Double?) {
        focusLocked = position != nil
        configure { d in
            if let position {
                guard d.isLockingFocusWithCustomLensPositionSupported else { return }
                d.setFocusModeLocked(lensPosition: Float(min(max(position, 0), 1)), completionHandler: nil)
            } else if d.isFocusModeSupported(.continuousAutoFocus) {
                if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                d.focusMode = .continuousAutoFocus
            }
        }
    }

    /// point は表示映像の左上原点 0...1
    func focus(at point: CGPoint) {
        guard !focusLocked else { return }   // ロック中はタップで動かさない
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.position == .front {
                // 鏡写しのため位置の指定はせず、自動で合わせ直す
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                return
            }
            let p: CGPoint
            switch self.previewAngle {
            case 90: p = CGPoint(x: point.y, y: 1 - point.x)
            case 180: p = CGPoint(x: 1 - point.x, y: 1 - point.y)
            default: p = point
            }
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = p
                device.focusMode = .autoFocus
            }
        }
    }

    func setZoom(_ factor: Double) {
        let limit = ranges.maxZoom
        configure { d in
            d.videoZoomFactor = min(max(CGFloat(factor), d.minAvailableVideoZoomFactor), CGFloat(limit))
        }
    }

    /// 約1秒かけて指定の倍率へ滑らかに動かす
    func zoom(to factor: Double) {
        let limit = ranges.maxZoom
        configure { d in
            let target = min(max(CGFloat(factor), d.minAvailableVideoZoomFactor), CGFloat(limit))
            let steps = abs(log2(Double(target / d.videoZoomFactor)))
            guard steps > 0.01 else { return }
            d.ramp(toVideoZoomFactor: target, withRate: Float(max(steps, 0.3)))
        }
    }

    /// 押している間だけ滑らかにズームする。0で停止。
    func zoomDrive(_ direction: Int) {
        let limit = ranges.maxZoom
        configure { d in
            if direction == 0 { d.cancelVideoZoomRamp(); return }
            let target = direction > 0 ? CGFloat(limit) : d.minAvailableVideoZoomFactor
            d.ramp(toVideoZoomFactor: target, withRate: 1.0)
        }
    }

    /// ホイール1刻みぶんのズーム
    func zoomStep(_ direction: Int) {
        configure { d in
            let limit = min(d.maxAvailableVideoZoomFactor, 30)
            let next = d.videoZoomFactor * pow(1.03, CGFloat(direction))
            d.videoZoomFactor = min(max(next, d.minAvailableVideoZoomFactor), limit)
        }
    }

    // MARK: 向き

    func setInterfaceAngle(_ angle: CGFloat) {
        queue.async {
            guard self.previewAngle != angle || self.coordinator != nil, !self.recording else { return }
            self.previewAngle = angle
            self.rotateConnections()
        }
    }

    private func rotateConnections() {
        let rotation = coordinator?.videoRotationAngleForHorizonLevelCapture ?? previewAngle
        guard let connection = frames.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(rotation) { connection.videoRotationAngle = rotation }
        // フロントは画面だけ鏡写しにし（描画側で行う）、録画はそのままの向きで残す
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        renderer.setMirrored(coordinator != nil)
    }

    // MARK: 録画

    func toggleRecording() {
        // ジンバルの録画ボタンが音量ボタンとしても届いた場合の二重反応を防ぐ
        guard Date().timeIntervalSince(lastToggle) > 0.7 else { return }
        lastToggle = Date()
        queue.async {
            guard self.configured else { return }
            if self.recording { self.endRecording() } else { self.beginRecording() }
        }
    }

    /// 今映っているコマを写真として保存する。録画中でも録画は続く。
    func takePhoto() { frameQueue.async { self.photoWanted = true } }

    private func savePhoto(_ buffer: CVPixelBuffer) {
        photoQueue.async {
            let image = CIImage(cvPixelBuffer: buffer)
            guard let space = CGColorSpace(name: CGColorSpace.displayP3),
                  let data = self.photoContext.heifRepresentation(of: image, format: .RGBA8, colorSpace: space, options: [:])
                    ?? self.photoContext.jpegRepresentation(of: image, colorSpace: space, options: [:]) else {
                self.report("写真を作れませんでした"); return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    self.report("写真への保存が許可されていません。設定アプリの「Shibori」で許可してください"); return
                }
                PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
                } completionHandler: { ok, _ in self.report(ok ? "写真を保存しました" : "写真を保存できませんでした") }
            }
        }
    }

    private func beginRecording() {
        guard session.isRunning, frames.connection(with: .video)?.isActive == true else {
            report("カメラの準備ができていません"); return
        }
        guard let video = frames.recommendedVideoSettings(forVideoCodecType: active.codec.type, assetWriterOutputFileType: .mov) as? [String: Any] else {
            report("この収録形式では録画を始められません"); return
        }
        let hasMic = audio.connection(with: .audio) != nil
        let sound = hasMic ? audio.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] : nil
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd_HHmmss"
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = folder.appendingPathComponent("Shibori_\(stamp.string(from: Date()))_\(active.rate.label).mov")
        do {
            let next = try Recorder(url: url, videoSettings: video, audioSettings: sound)
            recording = true
            frameQueue.async { self.recorder = next }
            DispatchQueue.main.async { self.isRecording = true }
        } catch {
            report("録画を始められませんでした: \(error.localizedDescription)")
        }
    }

    private func endRecording() {
        recording = false
        frameQueue.async {
            guard let done = self.recorder else { return }
            self.recorder = nil
            let dropped = done.dropped
            done.finish { saved, error in self.finished(done.url, saved: saved, error: error, dropped: dropped) }
        }
    }

    private func finished(_ url: URL, saved: Bool, error: Error?, dropped: Int) {
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordStart = nil
            self.updateFreeSpace()
            if !saved { self.message = "録画に失敗しました: \(error?.localizedDescription ?? "映像が届きませんでした")" }
        }
        // 録画中に端末の向きが変わっていたら、ここで合わせ直す
        queue.async { self.rotateConnections() }
        guard saved else { return }
        let extra = dropped > 2 ? "（\(dropped)コマ抜けました）" : ""
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                self.report("「ファイル」アプリのShiboriフォルダに保存しました" + extra)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
            } completionHandler: { ok, _ in
                self.report((ok ? "写真アプリに保存しました" : "写真アプリに保存できず、「ファイル」アプリのShiboriフォルダに残しました") + extra)
            }
        }
    }

    private func updateFreeSpace() {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeBytes = v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func refresh() {
        queue.async {
            guard let d = self.device else { return }
            var r = Readout()
            r.aperture = Double(d.lensAperture)
            r.seconds = d.exposureDuration.seconds
            r.iso = Double(d.iso)
            r.focus = Double(d.lensPosition)
            r.zoom = Double(d.videoZoomFactor)
            var gains = d.deviceWhiteBalanceGains
            let top = d.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), top)
            gains.greenGain = min(max(gains.greenGain, 1), top)
            gains.blueGain = min(max(gains.blueGain, 1), top)
            let white = d.temperatureAndTintValues(for: gains)
            if white.temperature.isFinite, white.tint.isFinite {
                r.kelvin = (Double(white.temperature) / 10).rounded() * 10
                r.tint = Double(white.tint).rounded()
            }
            r.variableAperture = d.activeFormat.minLensAperture < d.activeFormat.maxLensAperture
            r.levels = self.audio.connection(with: .audio)?.audioChannels.map(\.averagePowerLevel) ?? []
            let next = r
            DispatchQueue.main.async { if self.readout != next { self.readout = next } }
        }
    }

    // MARK: 被写体の追尾

    /// 表示映像の左上原点 0...1 の位置にある被写体を追い始める。
    func track(at point: CGPoint) {
        trackQueue.async { self.pending = .point(self.isFront ? CGPoint(x: 1 - point.x, y: point.y) : point) }
    }

    /// 写っているものから、人を優先して自動で選ぶ。
    func trackAutomatically() { trackQueue.async { self.pending = .automatic } }

    func stopTracking() {
        trackQueue.async {
            self.clearTracking()
            DispatchQueue.main.async { self.trackBox = nil; self.trackNote = ""; self.onTrack?(nil, 1) }
        }
    }

    private func clearTracking() {
        tracker = nil
        template = nil
        pending = nil
        person = false
    }

    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Visionの座標（左下原点）と表示の座標（左上原点）を入れ替える
    private func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    private func people(in buffer: CVPixelBuffer) -> [CGRect] {
        let bodies = VNDetectHumanRectanglesRequest()
        bodies.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([bodies, faces])
        let found = (bodies.results ?? []).map(\.boundingBox)
        // 体が見つからないときだけ顔を使う
        return (found.isEmpty ? (faces.results ?? []).map(\.boundingBox) : found).map(flip)
    }

    /// 背景から浮いて見える物の範囲
    private func objects(in buffer: CVPixelBuffer) -> [CGRect] {
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
        return (request.results?.first?.salientObjects ?? []).map { flip($0.boundingBox) }
            .filter { $0.width * $0.height > 0.002 && $0.width * $0.height < 0.25 }
    }

    private func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat { hypot(r.midX - p.x, r.midY - p.y) }

    private func beginTracking(_ start: TrackStart, _ buffer: CVPixelBuffer) {
        let middle = CGPoint(x: 0.5, y: 0.5)
        let humans = people(in: buffer)
        var hit: CGRect?
        var target = middle
        var label = ""
        person = false
        switch start {
        case .point(let p):
            target = p
            hit = humans.filter { $0.contains(p) }.max { $0.width * $0.height < $1.width * $1.height }
            person = hit != nil
            if hit == nil { hit = objects(in: buffer).filter { $0.contains(p) }.min { distance($0, p) < distance($1, p) } }
        case .automatic, .center:
            // 大きく、中央に近い人を選ぶ
            hit = humans.max { $0.width * $0.height * (1.2 - distance($0, middle)) < $1.width * $1.height * (1.2 - distance($1, middle)) }
            person = hit != nil
            if hit == nil { hit = objects(in: buffer).filter { distance($0, middle) < 0.4 }.min { distance($0, middle) < distance($1, middle) } }
        }
        let wide = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
        let w: CGFloat = wide > 1 ? 0.10 : 0.17, h = w * wide * 1.3
        let around = CGRect(x: target.x - w / 2, y: target.y - h / 2, width: w, height: h)
        let box = (hit ?? around).intersection(Self.unit)
        guard !box.isNull, box.width > 0.01, box.height > 0.01 else { return }
        label = person ? "人を追います" : hit != nil ? "物を追います" : "この範囲を追います"
        lastBox = box
        lastSeen = Date()
        frameTurn = 0
        seed(box, grayImage(buffer), newTemplate: true)
        DispatchQueue.main.async { self.trackNote = label }
    }

    private func seed(_ box: CGRect, _ image: TrackImage?, newTemplate: Bool) {
        sequence = VNSequenceRequestHandler()
        let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: flip(box)))
        request.trackingLevel = .accurate
        tracker = request
        visionMisses = 0
        guard let image else { return }
        if newTemplate {
            template = TemplateTracker(image: image, centerX: box.midX, centerY: box.midY, width: box.width, height: box.height)
        } else {
            template?.move(toX: box.midX, y: box.midY, in: image)
        }
    }

    private func updateTracking(_ buffer: CVPixelBuffer) {
        if let start = pending { pending = nil; beginTracking(start, buffer) }
        guard template != nil || tracker != nil, let image = grayImage(buffer) else { return }
        frameTurn += 1

        // 1. 覚えた見た目で探す
        var look: CGRect?
        var lookScore: Float = 0
        if let score = template?.update(image), let b = template?.box(in: image) {
            look = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            lookScore = score
        }

        // 2. Appleの追跡機能
        var vision: CGRect?
        if let request = tracker {
            do {
                try sequence.perform([request], on: buffer)
                if let seen = request.results?.first as? VNDetectedObjectObservation, seen.confidence > 0.3 {
                    request.inputObservation = seen
                    vision = flip(seen.boundingBox)
                    visionMisses = 0
                } else { visionMisses += 1 }
            } catch { visionMisses = 99 }
            if visionMisses > 8 { tracker = nil }
        }

        // 3. 2つの結果を突き合わせる
        var box: CGRect?
        if let v = vision, let l = look {
            if distance(v, CGPoint(x: l.midX, y: l.midY)) < 0.12 { box = v }
            else if lookScore > 0.75 { box = l; seed(l, image, newTemplate: false) }   // 背景へ流れた追跡を戻す
            else { box = v; template?.move(toX: v.midX, y: v.midY, in: image) }
        } else {
            box = vision ?? look
            if look != nil, vision == nil, tracker == nil, frameTurn % 15 == 0, let l = look { seed(l, image, newTemplate: false) }
        }

        // 4. 人なら、ときどき検出し直してずれを直し、見失ったら探し直す
        let missing = Date().timeIntervalSince(lastSeen)
        if person, box == nil ? frameTurn % 4 == 0 : frameTurn % 15 == 0 {
            let near = CGPoint(x: (box ?? lastBox).midX, y: (box ?? lastBox).midY)
            let limit: CGFloat = box == nil ? 0.25 + CGFloat(missing) * 0.3 : 0.2
            if let again = people(in: buffer).filter({ distance($0, near) < limit }).min(by: { distance($0, near) < distance($1, near) }) {
                box = again
                seed(again, image, newTemplate: false)
            }
        }

        guard let found = box?.intersection(Self.unit), !found.isNull, found.width > 0.005 else {
            let gaveUp = missing > 5
            if gaveUp { clearTracking() }
            DispatchQueue.main.async {
                self.onTrack?(nil, 1)
                self.trackNote = gaveUp ? "" : "探しています"
                if gaveUp { self.trackBox = nil; self.message = "被写体を見失いました。もう一度選んでください" }
            }
            return
        }
        lastBox = found
        lastSeen = Date()
        let front = isFront
        let text = person ? "追尾中（人）" : "追尾中"
        DispatchQueue.main.async {
            self.trackBox = front ? CGRect(x: 1 - found.maxX, y: found.minY, width: found.width, height: found.height) : found
            self.trackNote = text
            // フロントは、上へ傾けると映る範囲が下がる
            self.onTrack?(CGPoint(x: found.midX - 0.5, y: (0.5 - found.midY) * (front ? -1 : 1)),
                          max(1, self.readout.zoom * self.lens.millimeters / 24))
        }
    }

    /// 追尾用に、長辺320画素ほどへ縮めた明るさと色を取り出す。
    private func grayImage(_ buffer: CVPixelBuffer) -> TrackImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) == 2, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1), ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), crow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        // 10bitは上位バイトだけを使う
        let size = Self.eightBit.contains(CVPixelBufferGetPixelFormatType(buffer)) ? 1 : 2
        let top = size - 1
        let step = max(1, max(w, h) / 320)
        var image = TrackImage(width: w / step, height: h / step)
        let count = image.width * image.height
        image.luma.reserveCapacity(count)
        image.cb.reserveCapacity(count)
        image.cr.reserveCapacity(count)
        for y in 0..<image.height {
            let line = y * step * row
            let cline = min(y * step * ch / h, ch - 1) * crow
            for x in 0..<image.width {
                let c = cline + min(x * step * cw / w, cw - 1) * 2 * size
                image.luma.append(base.load(fromByteOffset: line + x * step * size + top, as: UInt8.self))
                image.cb.append(chroma.load(fromByteOffset: c + top, as: UInt8.self))
                image.cr.append(chroma.load(fromByteOffset: c + size + top, as: UInt8.self))
            }
        }
        return image
    }

    private func updateHistogram(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let wide = !Self.eightBit.contains(CVPixelBufferGetPixelFormatType(buffer))
        var bins = [Float](repeating: 0, count: 64)
        for y in stride(from: 0, to: h, by: 12) {
            for x in stride(from: 0, to: w, by: 12) {
                // 10bitは上位バイトだけで十分
                let v = base.load(fromByteOffset: y * row + (wide ? x * 2 + 1 : x), as: UInt8.self)
                bins[Int(v) / 4] += 1
            }
        }
        let peak = max(bins.max() ?? 1, 1)
        let result = bins.map { ($0 / peak).squareRoot() }
        DispatchQueue.main.async { self.histogram = result }
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audio {
            recorder?.appendAudio(sampleBuffer)
            return
        }
        if let recorder {
            if recorder.appendVideo(sampleBuffer) { DispatchQueue.main.async { self.recordStart = Date() } }
            if recorder.error != nil { queue.async { if self.recording { self.endRecording() } } }
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if photoWanted, recorder?.paused != true {
            photoWanted = false
            savePhoto(buffer)
        }
        renderer.show(buffer)
        frameCount += 1
        // 追尾の計算が録画を待たせないよう、別のキューで1コマずつ行う
        guard !analyzing else { return }
        analyzing = true
        let histogramTurn = frameCount - lastHistogram >= 6
        if histogramTurn { lastHistogram = frameCount }
        trackQueue.async {
            self.updateTracking(buffer)
            if histogramTurn { self.updateHistogram(buffer) }
            self.frameQueue.async { self.analyzing = false }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === frames { recorder?.noteDrop() }
    }
}
