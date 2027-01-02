import AVFoundation
import AVKit
import Photos
import UIKit
import VideoToolbox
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
    /// カメラを動かす間隔。fast なら2倍の速さにする。
    func sensorDuration(_ fast: Bool) -> CMTime {
        fast ? CMTime(value: duration.value, timescale: duration.timescale * 2) : duration
    }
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

/// 1台のカメラと、その映像の受け口
private final class Feed {
    let device: AVCaptureDevice
    let input: AVCaptureDeviceInput
    let output = AVCaptureVideoDataOutput()
    /// 追尾とモニター用の、手ブレ補正を掛けない映像。補正した映像は1秒ほど遅れて届く。
    let monitor = AVCaptureVideoDataOutput()
    var hasMonitor = false
    /// 遅れの少ない標準プレビュー
    let preview = AVCaptureVideoPreviewLayer()
    /// 収録の2倍の速さで撮って、表示の遅れを減らしている
    var doubled = false
    /// フロントカメラだけで使う
    let coordinator: AVCaptureDevice.RotationCoordinator?

    init?(_ device: AVCaptureDevice) {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        self.device = device
        self.input = input
        coordinator = device.position == .front ? AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil) : nil
        output.alwaysDiscardsLateVideoFrames = true
        monitor.alwaysDiscardsLateVideoFrames = true
    }

    func serves(_ lens: Lens) -> Bool { device.deviceType == lens.type && device.position == lens.position }
}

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
    /// すぐに切り替えられるレンズの説明
    @Published private(set) var warmNote = ""
    @Published private(set) var trackBox: CGRect?   // 左上原点、0...1
    /// 引き金を引いたら追う相手の範囲
    @Published private(set) var candidateBox: CGRect?
    @Published var message: String?

    let renderer: PreviewRenderer
    /// 追尾中のずれ（右・上が正）。nilなら見失いか停止。
    /// 最後の値は、その映像が撮られた時刻。
    var onTrack: ((CGPoint?, CGSize, Double) -> Void)?
    /// 受信ログに残す追尾の記録
    var onLog: ((String) -> Void)?

    private var session = AVCaptureSession()
    private let queue = DispatchQueue(label: "camera.session")
    private let frameQueue = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private var audio = AVCaptureAudioDataOutput()

    // 以下は queue だけで使う
    private var feeds: [Feed] = []   // 起動しているカメラ。feed 以外は待機中
    private var feed: Feed?
    private var device: AVCaptureDevice? { feed?.device }
    private var lensNow = Lens.standard
    private var hasMic = false
    private var wantsRunning = false
    private var warmBlocked = false
    private var monitorBlocked = false
    private var fastBlocked = false
    private var buildIssue = ""              // 同時起動できなかった理由
    private var coolUntil = Date.distantPast
    private var active = RecordSettings()
    private var wanted: [ExposureParam: Double] = [:]
    private var recency: [ExposureParam] = []
    private var angle: Double?
    private var configured = false
    private var recording = false
    private var stopping = false
    private var stopCount = 0
    private var previewAngle: CGFloat = 0

    // 以下は frameQueue だけで使う
    private var frameCount = 0
    private var lastHistogram = 0
    private var analyzing = false
    private var recorder: Recorder?
    private weak var liveOutput: AVCaptureOutput?
    private weak var liveMonitor: AVCaptureOutput?   // 追尾と表示に使う
    private var liveClock: CMClock?
    private var recordFrom = 0.0             // この時刻より後に撮られたコマから残す
    private var recordUntil: Double?
    private var liveDevice: AVCaptureDevice?
    private var liveMillimeters = 24.0
    private var frameGap = 0.0               // 録画に残すコマの最小間隔（秒）
    private var lastKept = CMTime.invalid
    private var photoTimes: [Double] = []    // ボタンを押した時刻
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .utility)
    private lazy var photoContext = CIContext()   // photoQueue だけで使う

    // 以下は trackQueue だけで使う
    private enum TrackStart { case point(CGPoint), automatic }
    private let trackQueue = DispatchQueue(label: "camera.track", qos: .userInitiated)
    private var tracker: VNTrackObjectRequest?
    private var sequence = VNSequenceRequestHandler()
    private var pending: TrackStart?
    private var template: TemplateTracker?
    private var visionMisses = 0
    private var frameTurn = 0
    private var following = false
    private var picker: PersonPicker?
    private var confirmed = Date.distantPast         // 最後に人として検出できた時刻
    private var anchor: (buffer: CVPixelBuffer, image: TrackImage, box: CGRect)?
    private var lastFocal = 0.0
    private var settleUntil: Date?
    private var lastImage: TrackImage?       // 最後に解析した映像
    private var before: (image: TrackImage, ratio: Double)?   // レンズを替える直前の映像と、そこからの画角の変化
    private var candidate: Choice?           // 引き金を引いたら追う相手
    private var wantsCandidate = false
    private var candidateTried = Date.distantPast
    private var crop = 1.0                   // 中央を何倍に拡大して解析しているか
    private var cropChanged = Date.distantPast
    private var lastLens = 0.0
    private lazy var cropContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    private var zoomedAt = Date.distantPast
    private var chosenAt = Date.distantPast
    private static let smallest: CGFloat = 0.008   // 画面に対する面積
    private var lostAt: Date?
    private var lastReport = Date.distantPast
    private var reportCount = 0
    private var person = false
    private var lastBox = CGRect.zero
    private var lastSeen = Date()
    private var isFront = false
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var lastFocus = Date.distantPast
    private var focusedAt = CGPoint(x: -1, y: -1)

    private var timer: Timer?
    private var lastToggle = Date.distantPast
    private var button = RecordButton()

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
                self.wantsRunning = true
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
            self.wantsRunning = false
            if self.recording { self.endRecording() }
            self.session.stopRunning()
        }
    }

    private func setup(_ initial: RecordSettings, audio: Bool) {
        hasMic = audio
        let center = NotificationCenter.default
        center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { if self.recording { self.endRecording() } }
        }
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            let failed = note.object as AnyObject?
            self.queue.async {
                guard failed === self.session, self.wantsRunning else { return }
                if self.recording { self.endRecording() }
                // 複数カメラの同時起動が原因のことがあるので、1台で立て直す
                self.warmBlocked = self.warmBlocked || self.feeds.count > 1
                self.monitorBlocked = self.monitorBlocked || self.feeds.contains { $0.hasMonitor }
                _ = self.open(self.lensNow, self.active)
            }
        }
        configured = open(.standard, initial) || open(.standard, RecordSettings())
        if !configured { report("背面カメラを開けませんでした") }
    }

    // MARK: 複数カメラの準備

    private func camera(for lens: Lens) -> AVCaptureDevice? {
        AVCaptureDevice.default(lens.type, for: .video, position: lens.position)
    }

    /// 切り替え順に入っているレンズ。今のレンズの次から並べる。
    private func rotationLenses(from lens: Lens) -> [Lens] {
        let names = (UserDefaults.standard.string(forKey: "lensCycle") ?? CameraScreen.defaultCycle).split(separator: ",").map(String.init)
        let list = Lens.all.filter { names.contains($0.name) }
        guard let i = list.firstIndex(of: lens) else { return list }
        return Array(list[(i + 1)...] + list[..<i])
    }

    /// 今の映像を止めて、カメラの構成を作り直す。録画中は使わない。
    private func open(_ lens: Lens, _ s: RecordSettings) -> Bool {
        guard let main = camera(for: lens) else { return false }
        let zoom = feed?.device == main && lens == lensNow ? main.videoZoomFactor : CGFloat(lens.zoom)
        let sameCamera = feed?.device == main
        close()

        var devices = [main]
        for l in rotationLenses(from: lens) {
            if let d = camera(for: l), !devices.contains(d) { devices.append(d) }
        }
        let allowed = UserDefaults.standard.object(forKey: "warmLenses") as? Bool ?? true
        let fast = (UserDefaults.standard.object(forKey: "fastPreview") as? Bool ?? true) && !fastBlocked && Date() > coolUntil && s.rate.fps <= 30
        buildIssue = ""
        var built: (AVCaptureSession, [Feed], AVCaptureAudioDataOutput)?
        if allowed, !warmBlocked, Date() > coolUntil, devices.count > 1, AVCaptureMultiCamSession.isMultiCamSupported {
            let sets = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
                                                        mediaType: .video, position: .unspecified).supportedMultiCamDeviceSets
            // 全部が無理なら、次に使う順で台数を減らして試す
            for n in stride(from: devices.count, through: 2, by: -1) where built == nil {
                let part = Array(devices.prefix(n))
                guard sets.contains(where: { Set(part).isSubset(of: $0) }) else { continue }
                if fast { built = build(part, s, multi: true, fast: true) }
                if built == nil { built = build(part, s, multi: true, fast: false) }
            }
        }
        if built == nil, fast { built = build([main], s, multi: false, fast: true) }
        if built == nil { built = build([main], s, multi: false, fast: false) }
        guard let (newSession, newFeeds, newAudio) = built, let first = newFeeds.first else { return false }

        session = newSession
        feeds = newFeeds
        audio = newAudio
        for f in feeds where f !== first {
            relax(f.device)
            if let l = rotationLenses(from: lens).first(where: { f.serves($0) }) { setZoom(f.device, CGFloat(l.zoom)) }
        }
        if !sameCamera { resetManual(); relax(main) }
        setZoom(main, zoom)
        rotateConnections()
        activate(first, lens, s)
        describeWarm(allowed: allowed, wanted: devices.count)
        if wantsRunning { session.startRunning() }
        return true
    }

    private func close() {
        session.stopRunning()
        session.beginConfiguration()
        session.outputs.forEach { session.removeOutput($0) }
        session.inputs.forEach { session.removeInput($0) }
        session.commitConfiguration()
        feeds = []
        feed = nil
    }

    private func build(_ devices: [AVCaptureDevice], _ s: RecordSettings, multi: Bool, fast: Bool) -> (AVCaptureSession, [Feed], AVCaptureAudioDataOutput)? {
        let next = multi ? AVCaptureMultiCamSession() : AVCaptureSession()
        let sound = AVCaptureAudioDataOutput()
        next.beginConfiguration()
        if !multi { next.sessionPreset = .inputPriority }
        next.automaticallyConfiguresCaptureDeviceForWideColor = false
        if hasMic, let mic = AVCaptureDevice.default(for: .audio), let micInput = try? AVCaptureDeviceInput(device: mic), next.canAddInput(micInput) {
            next.addInput(micInput)
            sound.setSampleBufferDelegate(self, queue: frameQueue)
            if next.canAddOutput(sound) { next.addOutput(sound) }
        }
        var list: [Feed] = []
        for device in devices {
            guard let f = Feed(device), tune(device, s, multi: multi, fast: fast), attach(f, to: next, s) else { break }
            // 接続で形式が変わることがあるので、もう一度合わせる
            guard tune(device, s, multi: multi, fast: fast) else { break }
            f.doubled = fast
            // 実際に使うコマ数を伝えると、同時起動の負荷が軽く見積もられる
            if multi { f.input.videoMinFrameDurationOverride = s.rate.sensorDuration(fast) }
            list.append(f)
        }
        let complete = list.count == devices.count
        next.commitConfiguration()
        var usable = complete && settle(list, s)
        if let m = next as? AVCaptureMultiCamSession {
            if m.hardwareCost > 1 || m.systemPressureCost > 2.5 { usable = false }
            // 熱と電力の負荷は1を超えると長くは続かないが、熱くなれば coolDown で待機中のカメラを止める
            if !usable {
                buildIssue += complete ? String(format: " %d台%@負荷%.3f/%.2f", devices.count, fast ? "倍速" : "", m.hardwareCost, m.systemPressureCost)
                    : " \(devices.count)台\(fast ? "倍速" : "")対応形式なし"
            }
        }
        guard usable else {
            next.beginConfiguration()
            next.outputs.forEach { next.removeOutput($0) }
            next.inputs.forEach { next.removeInput($0) }
            next.commitConfiguration()
            return nil
        }
        return (next, list, sound)
    }

    private func attach(_ f: Feed, to session: AVCaptureSession, _ s: RecordSettings) -> Bool {
        guard session.canAddInput(f.input) else { return false }
        session.addInputWithNoConnections(f.input)
        guard session.canAddOutput(f.output) else { return false }
        session.addOutputWithNoConnections(f.output)
        f.output.setSampleBufferDelegate(self, queue: frameQueue)
        guard let port = f.input.ports(for: .video, sourceDeviceType: f.device.deviceType, sourceDevicePosition: f.device.position).first else { return false }
        let connection = AVCaptureConnection(inputPorts: [port], output: f.output)
        guard session.canAddConnection(connection) else { return false }
        session.addConnection(connection)
        f.preview.setSessionWithNoConnection(session)
        let display = AVCaptureConnection(inputPort: port, videoPreviewLayer: f.preview)
        guard session.canAddConnection(display) else { return false }
        session.addConnection(display)
        if s.stabilization != .off, !monitorBlocked, session.canAddOutput(f.monitor) {
            session.addOutputWithNoConnections(f.monitor)
            let second = AVCaptureConnection(inputPorts: [port], output: f.monitor)
            if session.canAddConnection(second) {
                session.addConnection(second)
                f.monitor.setSampleBufferDelegate(self, queue: frameQueue)
                f.hasMonitor = true
            } else {
                session.removeOutput(f.monitor)
            }
        }
        return true
    }

    private func detach(_ f: Feed) {
        if let display = f.preview.connection { session.removeConnection(display) }
        session.removeOutput(f.output)
        if f.hasMonitor { session.removeOutput(f.monitor); f.hasMonitor = false }
        session.removeInput(f.input)
    }

    /// カメラ本体を収録形式に合わせる。
    private func tune(_ device: AVCaptureDevice, _ s: RecordSettings, multi: Bool, fast: Bool) -> Bool {
        guard let format = self.format(for: s, on: device, multi: multi, fast: fast), (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        // 速さのために可変絞りを失う形式は使わない
        if fast, format.minLensAperture == format.maxLensAperture,
           let usual = self.format(for: s, on: device, multi: multi, fast: false), usual.minLensAperture < usual.maxLensAperture { return false }
        let zoom = device.videoZoomFactor
        if device.activeFormat != format { device.activeFormat = format }
        device.activeColorSpace = s.color.space
        let duration = s.rate.sensorDuration(fast)
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.isSubjectAreaChangeMonitoringEnabled = false
        device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        return true
    }

    /// 映像の受け口をそろえる。全カメラで同じ画素形式にして、録画中に切り替えても書き込めるようにする。
    private func settle(_ list: [Feed], _ s: RecordSettings, pixel fixed: OSType? = nil) -> Bool {
        let readable = Self.tenBit420 + [Self.tenBit422] + Self.eightBit
        let order = fixed.map { [$0] } ?? (s.color.needs10bit || s.codec.isProRes ? readable : Array(readable.reversed()))
        guard let pixel = order.first(where: { p in list.allSatisfy { $0.output.availableVideoPixelFormatTypes.contains(p) } }) else { return false }
        for f in list {
            f.output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixel]
            guard f.output.availableVideoCodecTypesForAssetWriter(writingTo: .mov).contains(s.codec.type) else { return false }
            if let connection = f.output.connection(with: .video), connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode =
                    f.device.activeFormat.isVideoStabilizationModeSupported(s.stabilization.mode) ? s.stabilization.mode : .off
            }
            if f.hasMonitor {
                let usual = f.monitor.availableVideoPixelFormatTypes
                let choice = (s.color.needs10bit ? Self.tenBit420 : Array(Self.eightBit.reversed())) + [pixel]
                if let p = choice.first(where: { usual.contains($0) }) {
                    f.monitor.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: p]
                }
                if let connection = f.monitor.connection(with: .video), connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .off
                }
            }
        }
        return true
    }

    /// 起動済みのカメラを表示・録画の対象にする。
    private func activate(_ f: Feed, _ lens: Lens, _ s: RecordSettings) {
        feed = f
        lensNow = lens
        let output = f.output
        let front = lens.isFront
        let quick: AVCaptureOutput = f.hasMonitor ? f.monitor : f.output
        let clock = session.synchronizationClock
        let camera = f.device, millimeters = lens.millimeters, gap = f.doubled ? s.rate.duration.seconds * 0.75 : 0
        frameQueue.async {
            self.liveOutput = output
            self.liveMonitor = quick
            self.liveClock = clock
            self.liveDevice = camera
            self.liveMillimeters = millimeters
            self.frameGap = gap
        }
        trackQueue.async { self.isFront = front }
        renderer.setMirrored(front)
        renderer.setPreviews(feeds.map(\.preview), active: f.preview)
        adopt(s)
        DispatchQueue.main.async { self.lens = lens }
    }

    private func setZoom(_ device: AVCaptureDevice, _ factor: CGFloat) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        device.unlockForConfiguration()
    }

    /// 待機中も明るさ・色・ピントを自動で合わせ続ける。
    private func relax(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.exposureMode != .continuousAutoExposure, device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.whiteBalanceMode != .continuousAutoWhiteBalance, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        if device.focusMode != .continuousAutoFocus, device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        device.setExposureTargetBias(0, completionHandler: nil)
    }

    /// レンズごとに範囲が違うため、切り替えたら手動設定は自動に戻す。
    private func resetManual() {
        wanted = [:]
        recency = []
        angle = nil
        DispatchQueue.main.async {
            self.shutterAngle = nil
            self.kelvin = nil
            self.focusLocked = false
            self.bias = 0
        }
    }

    private func describeWarm(allowed: Bool, wanted count: Int) {
        let names = Lens.all.filter { l in feeds.contains { $0.serves(l) } }.map(\.name).joined(separator: "・")
        let text: String
        if feeds.count > 1 {
            text = "すぐ切り替わるレンズ: " + names + (feeds.count < count ? "（今の収録形式では、全部は同時に起動できません）" : "")
        } else if !allowed || count < 2 {
            text = ""
        } else if Date() < coolUntil {
            text = "本体が熱いため、カメラの待機を休んでいます"
        } else {
            text = "今の収録形式では、複数のカメラを同時に起動できません。4K・30fps以下のHEVCを試してください"
        }
        let speed = feed.map { f in String(format: "カメラは毎秒%.0fコマで動作中", active.rate.fps * (f.doubled ? 2 : 1)) } ?? ""
        let form = "\(active.resolution.rawValue) \(active.rate.label)fps \(active.codec.short) \(active.color.rawValue)"
        let detail = form + " カメラ\(feeds.count)台" + buildIssue
            + " 手ブレ補正\(active.stabilization.rawValue)" + (feed?.hasMonitor == true ? " 追尾用の映像あり" : "")
        DispatchQueue.main.async { self.onLog?("カメラ構成 " + detail) }
        let note = [text, speed].filter { !$0.isEmpty }.joined(separator: "\n")
        DispatchQueue.main.async { self.warmNote = note }
    }

    /// 切り替え順、待機、表示の速さの設定を変えたとき
    func refreshWarm() {
        queue.async {
            guard self.configured, !self.recording else { return }
            self.warmBlocked = false
            self.fastBlocked = false
            _ = self.open(self.lensNow, self.active)
        }
    }

    /// 熱くなったら、使っていないカメラを止める。
    private func slowDown() {
        fastBlocked = true
        for f in feeds where f.doubled {
            guard (try? f.device.lockForConfiguration()) != nil else { continue }
            f.device.activeVideoMaxFrameDuration = active.rate.duration
            f.device.activeVideoMinFrameDuration = active.rate.duration
            f.device.unlockForConfiguration()
            f.doubled = false
        }
        frameQueue.async { self.frameGap = 0 }
        adopt(active)
        describeWarm(allowed: true, wanted: feeds.count)
    }

    private func coolDown() {
        guard feeds.count > 1, let feed else { return }
        coolUntil = Date().addingTimeInterval(180)
        session.beginConfiguration()
        for f in feeds where f !== feed { detach(f) }
        session.commitConfiguration()
        feeds = [feed]
        describeWarm(allowed: true, wanted: 2)
        report("本体が熱くなったため、待機中のカメラを止めました。レンズの切り替えに少し時間がかかります")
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
            if !self.open(self.lensNow, next) {
                self.report("\(next.resolution.rawValue)・\(next.rate.label)fps・\(next.color.rawValue)・\(next.codec.short) の組み合わせは、このレンズでは使えません")
                _ = self.open(self.lensNow, previous)
            }
        }
    }

    private static let tenBit422 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    private static let tenBit420 = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
    private static let eightBit = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                   kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]

    private func format(for s: RecordSettings, on device: AVCaptureDevice, multi: Bool, fast: Bool) -> AVCaptureDevice.Format? {
        let fps = s.rate.fps * (fast ? 2 : 1)
        let matches = device.formats.filter { f in
            if multi && !f.isMultiCamSupported { return false }
            let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard size.width == s.resolution.width, size.height == s.resolution.height else { return false }
            guard f.supportedColorSpaces.contains(s.color.space) else { return false }
            guard f.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= fps + 0.01 && $0.maxFrameRate >= fps - 0.01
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

    /// 今のカメラの範囲を画面に伝え、露出の設定を反映する。
    private func adopt(_ s: RecordSettings) {
        guard let device else { return }
        let format = device.activeFormat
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
        r.maxSeconds = min(format.maxExposureDuration.seconds, s.rate.sensorDuration(feed?.doubled == true).seconds)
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
    }

    private func clampSeconds(_ v: Double, _ r: Ranges) -> Double { min(max(v, r.minSeconds), r.maxSeconds) }

    func select(_ next: Lens) {
        if next.sharesCamera(with: lens) {
            // 同じカメラの中での切り替えはズームだけ
            lens = next
            queue.async { self.lensNow = next }
            zoom(to: next.zoom)
            return
        }
        // 後ろのカメラどうしなら追尾を続ける。画角の違いは updateTracking で合わせる。
        if next.isFront || lens.isFront { stopTracking() }
        queue.async {
            guard self.configured, let old = self.feed else { return }
            if let ready = self.feeds.first(where: { $0.serves(next) }) {
                // 待機中のカメラなので、表示と録画の元を替えるだけ
                self.resetManual()
                self.setZoom(ready.device, CGFloat(next.zoom))
                self.activate(ready, next, self.active)
                self.relax(old.device)
            } else if self.recording {
                guard self.exchange(old, for: next) else { return }
            } else if !self.open(next, self.active) {
                var fallback = RecordSettings()
                fallback.resolution = .hd
                fallback.rate = .f30
                if self.open(next, RecordSettings()) || self.open(next, fallback) {
                    self.report("\(next.name)では今の収録形式が使えないため、設定を変更しました")
                } else {
                    _ = self.open(self.lensNow, self.active)
                    self.report("\(next.name)に切り替えられませんでした")
                }
            }
        }
    }

    /// 録画を続けたまま、待機していないカメラへ入れ替える。映像は一瞬止まる。
    private func exchange(_ old: Feed, for next: Lens) -> Bool {
        let multi = session is AVCaptureMultiCamSession
        guard let device = camera(for: next), format(for: active, on: device, multi: multi, fast: false) != nil, let added = Feed(device) else {
            report("\(next.name)は今の収録形式に対応していないため、録画中は切り替えられません")
            return false
        }
        let fast = old.doubled && format(for: active, on: device, multi: multi, fast: true) != nil
        added.doubled = fast
        let pixel = old.output.videoSettings[kCVPixelBufferPixelFormatTypeKey as String] as? OSType
        frameQueue.sync { self.recorder?.paused = true }
        defer { frameQueue.asyncAfter(deadline: .now() + 0.15) { self.recorder?.paused = false } }

        session.beginConfiguration()
        detach(old)
        var ok = tune(device, active, multi: multi, fast: fast) && attach(added, to: session, active) && tune(device, active, multi: multi, fast: fast)
        session.commitConfiguration()
        ok = ok && settle([added], active, pixel: pixel)
        if let m = session as? AVCaptureMultiCamSession, m.hardwareCost > 1 { ok = false }
        if !ok {
            session.beginConfiguration()
            detach(added)
            _ = attach(old, to: session, active)
            session.commitConfiguration()
            _ = settle([old], active, pixel: pixel)
            rotateConnections()
            report("\(next.name)に切り替えられませんでした")
            return false
        }
        feeds.removeAll { $0 === old }
        feeds.append(added)
        resetManual()
        relax(device)
        setZoom(device, CGFloat(next.zoom))
        rotateConnections()
        activate(added, next, active)
        return true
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
            let longest = min(f.maxExposureDuration.seconds, active.rate.sensorDuration(feed?.doubled == true).seconds)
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
            let p = self.sensorPoint(point)
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = p
                device.focusMode = .autoFocus
            }
        }
    }

    /// 表示映像の位置を、カメラのセンサー上の位置に直す
    private func sensorPoint(_ point: CGPoint) -> CGPoint {
        switch previewAngle {
        case 90: return CGPoint(x: point.y, y: 1 - point.x)
        case 180: return CGPoint(x: 1 - point.x, y: 1 - point.y)
        default: return point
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
            guard self.previewAngle != angle || self.feed?.coordinator != nil, !self.recording else { return }
            self.previewAngle = angle
            self.rotateConnections()
        }
    }

    private func rotateConnections() {
        for f in feeds {
            guard let connection = f.output.connection(with: .video) else { continue }
            let rotation = f.coordinator?.videoRotationAngleForHorizonLevelCapture ?? previewAngle
            if let display = f.preview.connection, display.isVideoRotationAngleSupported(rotation) { display.videoRotationAngle = rotation }
            if connection.isVideoRotationAngleSupported(rotation), connection.videoRotationAngle != rotation { connection.videoRotationAngle = rotation }
            if f.hasMonitor, let second = f.monitor.connection(with: .video) {
                if second.isVideoRotationAngleSupported(rotation), second.videoRotationAngle != rotation { second.videoRotationAngle = rotation }
                if second.isVideoMirroringSupported {
                    second.automaticallyAdjustsVideoMirroring = false
                    second.isVideoMirrored = false
                }
            }
            // フロントは画面だけ鏡写しにし（描画側で行う）、録画はそのままの向きで残す
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    // MARK: 録画

    func toggleRecording() {
        // ジンバルの録画ボタンが音量ボタンとしても届いた場合の二重反応を防ぐ
        guard Date().timeIntervalSince(lastToggle) > 0.7 else { return }
        lastToggle = Date()
        queue.async {
            guard self.configured else { return }
            if self.recording { self.finishSoon() } else { self.beginRecording() }
        }
    }

    /// ジンバルの録画ボタンやiPhoneの音量ボタン。1回で写真、2回で録画開始。止めるのは画面だけ。
    func pressRecordButton(_ kind: RecordButton.Press) {
        switch button.press(kind, recording: isRecording, time: Date().timeIntervalSinceReferenceDate) {
        case .none: break
        case .startRecording:
            lastToggle = Date()
            queue.async { if self.configured, !self.recording { self.beginRecording() } }
        case .photo: takePhoto()
        case .wait:
            DispatchQueue.main.asyncAfter(deadline: .now() + RecordButton.window) {
                if self.button.settle(time: Date().timeIntervalSinceReferenceDate) { self.takePhoto() }
            }
        }
    }

    /// 今映っているコマを写真として保存する。録画中でも録画は続く。
    func takePhoto() {
        let now = Date().timeIntervalSinceReferenceDate
        frameQueue.async { self.photoTimes.append(now) }
    }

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
        guard session.isRunning, let frames = feed?.output, frames.connection(with: .video)?.isActive == true else {
            report("カメラの準備ができていません"); return
        }
        guard var video = frames.recommendedVideoSettings(forVideoCodecType: active.codec.type, assetWriterOutputFileType: .mov) as? [String: Any] else {
            report("この収録形式では録画を始められません"); return
        }
        if var detail = video[AVVideoCompressionPropertiesKey] as? [String: Any], detail[AVVideoExpectedSourceFrameRateKey] != nil {
            detail[AVVideoExpectedSourceFrameRateKey] = Int(active.rate.fps.rounded())
            video[AVVideoCompressionPropertiesKey] = detail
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
            let now = Date()
            frameQueue.async {
                self.recordFrom = now.timeIntervalSinceReferenceDate
                self.recordUntil = nil
                self.recorder = next
            }
            DispatchQueue.main.async { self.isRecording = true; self.recordStart = now }
        } catch {
            report("録画を始められませんでした: \(error.localizedDescription)")
        }
    }

    /// 止めた瞬間までの映像が届くのを待ってから、ファイルを閉じる。
    private func finishSoon() {
        guard !stopping else { return }
        stopping = true
        stopCount += 1
        let now = Date().timeIntervalSinceReferenceDate, turn = stopCount
        frameQueue.async { self.recordUntil = now }
        queue.asyncAfter(deadline: .now() + 2.5) { if self.stopping, self.stopCount == turn { self.endRecording() } }
    }

    private func endRecording() {
        recording = false
        stopping = false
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
            if self.feeds.count > 1, self.feeds.contains(where: { [.serious, .critical, .shutdown].contains($0.device.systemPressureState.level) }) { self.coolDown() }
            if let feed = self.feed, feed.doubled, [.serious, .critical, .shutdown].contains(d.systemPressureState.level) { self.slowDown() }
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
            DispatchQueue.main.async { self.trackBox = nil; self.trackNote = ""; self.onTrack?(nil, .zero, 0) }
        }
    }

    private func clearTracking() {
        tracker = nil
        template = nil
        pending = nil
        person = false
        following = false
        picker = nil
        anchor = nil
        lostAt = nil
        settleUntil = nil
        lastImage = nil
        before = nil
        crop = 1
    }

    private func record(_ text: String) { DispatchQueue.main.async { self.onLog?(text) } }

    private static func center(_ r: CGRect) -> PersonPicker.Box { .init(x: r.midX, y: r.midY, width: r.width, height: r.height) }

    /// 切り替える前の映像全体を今の映像と照らし合わせ、カメラの位置の違いによるずれを直す。合ったら true。
    private func alignLenses(_ image: TrackImage) -> Bool {
        guard let old = before else { return false }
        before = nil
        let toWide = old.ratio < 1
        let ratio = toWide ? old.ratio : 1 / old.ratio
        let wideFocal = toWide ? lastFocal : lastFocal / old.ratio
        // 近い相手ほど大きくずれるので、6度ぶんまで探す
        let reach = min(0.35, 6 / FieldOfView.degrees(millimeters: wideFocal).short)
        guard let hit = LensAlign.find(tele: toWide ? old.image : image, in: toWide ? image : old.image, ratio: ratio, reach: reach) else {
            record(String(format: "レンズの位置合わせ 対象外 %.2f倍", old.ratio))
            return false
        }
        let good = hit.score > 0.75
        record(String(format: "レンズの位置合わせ ずれ%.3f,%.3f 似かた%.2f %@", hit.dx, hit.dy, hit.score, good ? "採用" : "不採用"))
        guard good else { return false }
        // 広角にしたときは相手もずれたぶん動き、望遠にしたときは逆向きに、倍率のぶん大きく動く
        let k = toWide ? 1.0 : -old.ratio
        let x = CGFloat(hit.dx * k), y = CGFloat(hit.dy * k)
        lastBox = lastBox.offsetBy(dx: x, dy: y)
        template?.move(toX: Double(lastBox.midX), y: Double(lastBox.midY), in: image)
        return true
    }

    /// 目印にならないほど小さい範囲を、同じ場所で広げる。
    private func enlarged(_ b: CGRect) -> CGRect {
        let area = max(b.width * b.height, 0.00001)
        guard area < Self.smallest else { return b }
        let k = (Self.smallest / area).squareRoot()
        let w: CGFloat = b.width * k, h: CGFloat = b.height * k
        return CGRect(x: b.midX - w / 2, y: b.midY - h / 2, width: w, height: h)
    }

    /// レンズや倍率が変わったぶん、覚えている位置と大きさを合わせ直す。
    private func rescale(_ m: Double, _ image: TrackImage, sameLens: Bool) {
        let b = lastBox, k = CGFloat(m)
        let left: CGFloat = 0.5 + (b.minX - 0.5) * k, top: CGFloat = 0.5 + (b.minY - 0.5) * k
        lastBox = CGRect(x: left, y: top, width: b.width * k, height: b.height * k)
        template?.magnify(m, width: image.width, height: image.height)
        picker?.magnify(m)
        guard abs(log(m)) > 0.1 else { return }   // ゆっくりしたズームは追跡機能が自分で合わせる
        anchor = nil
        tracker = nil
        if sameLens {
            // 解析の拡大率だけが変わった。映像は同じなので、そのまま続けられる。
            let visible = lastBox.intersection(Self.unit)
            if !visible.isNull, visible.width > 0.01, visible.height > 0.01 { seed(visible, image, newTemplate: false) }
            return
        }
        record(String(format: "画角が%.2f倍に変化", m))
        before = lastImage.map { ($0, (before?.ratio ?? 1) * m) }
        confirmed = Date()
        if !person { settleUntil = Date().addingTimeInterval(0.5); return }
        let visible = lastBox.intersection(Self.unit)
        if !visible.isNull, visible.width > 0.02, visible.height > 0.02 { seed(visible, nil, newTemplate: false) }
    }

    /// 解析で拡大する倍率を決める。広角で相手が小さいときに、中央だけを細かく見る。
    private func updateCrop(_ lens: Double, _ buffer: CVPixelBuffer) {
        if pending != nil { crop = 1; return }
        let ratio = lastLens > 0 ? lens / lastLens : 1, jumped = abs(log(ratio)) > 0.1
        if settleUntil != nil, !jumped { return }
        let limit = min(4, Double(max(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))) / 960)
        var want = 1.0
        if let since = lostAt, Date().timeIntervalSince(since) > 0.25 {
            want = 1   // 見失ったら全体から探す
        } else {
            let k = ratio / crop
            want = AnalysisZoom.choose(width: Double(lastBox.width) * k, height: Double(lastBox.height) * k,
                                       dx: Double(lastBox.midX - 0.5) * k, dy: Double(lastBox.midY - 0.5) * k, limit: limit)
        }
        let grow = want > crop * 1.5 && lostAt == nil && Date().timeIntervalSince(cropChanged) > 1
        guard jumped || want < crop * 0.7 || grow else { return }
        if abs(want / crop - 1) > 0.05 { record(String(format: "解析の拡大 %.1f倍", want)) }
        crop = want
        cropChanged = Date()
    }

    /// 追尾の計算を速くするため、長辺960画素の8bit映像に縮める。zoom が1より大きければ中央だけを切り出す。
    private func shrink(_ buffer: CVPixelBuffer, zoom: Double) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let ratio = min(1, 960 / Double(max(w, h)))
        let width = Int(Double(w) * ratio) / 2 * 2, height = Int(Double(h) * ratio) / 2 * 2
        if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
        if pool == nil || poolSize != CGSize(width: width, height: height) {
            poolSize = CGSize(width: width, height: height)
            pool = nil
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        var out: CVPixelBuffer?
        guard let transfer, let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }
        if zoom > 1.001 {
            CVBufferPropagateAttachments(buffer, out)
            let partWidth = CGFloat(w) / CGFloat(zoom), partHeight = CGFloat(h) / CGFloat(zoom)
            let left = (CGFloat(w) - partWidth) / 2, bottom = (CGFloat(h) - partHeight) / 2
            let part = CIImage(cvPixelBuffer: buffer).cropped(to: CGRect(x: left, y: bottom, width: partWidth, height: partHeight))
            let moved = part.transformed(by: CGAffineTransform(translationX: -left, y: -bottom))
            let fitted = moved.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / partWidth, y: CGFloat(height) / partHeight))
            cropContext.render(fitted, to: out, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: nil)
            return out
        }
        guard VTPixelTransferSessionTransferImage(transfer, from: buffer, to: out) == noErr else { return nil }
        return out
    }

    /// 追っている相手にピントを合わせ続ける。
    private func focusFollow(_ box: CGRect) {
        let p = CGPoint(x: box.midX, y: box.midY)
        guard !isFront, Date().timeIntervalSince(lastFocus) > 1.5, hypot(p.x - focusedAt.x, p.y - focusedAt.y) > 0.15 else { return }
        lastFocus = Date()
        focusedAt = p
        queue.async {
            guard let d = self.device, d.focusMode != .locked, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.continuousAutoFocus),
                  (try? d.lockForConfiguration()) != nil else { return }
            d.focusPointOfInterest = self.sensorPoint(p)
            d.focusMode = .continuousAutoFocus
            d.unlockForConfiguration()
        }
    }

    private static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Visionの座標（左下原点）と表示の座標（左上原点）を入れ替える
    private func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    /// 上半身を基準に人を探す。体の一部しか映っていなくても見つけられる。
    /// thorough なら、全身や顔からも探す。
    private func people(in buffer: CVPixelBuffer, thorough: Bool) -> [CGRect] {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
        let upper = VNDetectHumanRectanglesRequest()
        upper.upperBodyOnly = true
        try? handler.perform([upper])
        let found = (upper.results ?? []).filter { $0.confidence > 0.2 }.map { flip($0.boundingBox) }
        guard found.isEmpty, thorough else { return found }
        let whole = VNDetectHumanRectanglesRequest()
        whole.upperBodyOnly = false
        let faces = VNDetectFaceRectanglesRequest()
        let poses = VNDetectHumanBodyPoseRequest()
        try? handler.perform([whole, faces, poses])
        // 上半身にあたる範囲へ直す
        var bodies: [CGRect] = []
        for seen in whole.results ?? [] {
            let r = flip(seen.boundingBox)
            bodies.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height / 2))
        }
        if !bodies.isEmpty { return bodies }
        // 体の一部が隠れていても、関節の位置から上半身の範囲を見積もる
        for seen in poses.results ?? [] {
            guard let joints = try? seen.recognizedPoints(.all) else { continue }
            let upperJoints: [VNHumanBodyPoseObservation.JointName] = [.nose, .neck, .leftShoulder, .rightShoulder, .leftElbow, .rightElbow, .leftHip, .rightHip]
            let points = upperJoints.compactMap { joints[$0] }.filter { $0.confidence > 0.3 }.map { $0.location }
            guard points.count >= 3 else { continue }
            let xs = points.map { $0.x }, ys = points.map { $0.y }
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let wide = box.insetBy(dx: -box.width * 0.15 - 0.01, dy: -box.height * 0.15 - 0.01)
            bodies.append(flip(wide))
        }
        if !bodies.isEmpty { return bodies }
        for seen in faces.results ?? [] {
            let r = flip(seen.boundingBox)
            let w: CGFloat = r.width * 2.4, h: CGFloat = r.height * 3.2
            let top: CGFloat = r.minY - r.height * 0.3
            let body = CGRect(x: r.midX - w / 2, y: top, width: w, height: h).intersection(Self.unit)
            if !body.isNull { bodies.append(body) }
        }
        return bodies
    }

    /// 背景から浮いて見える物の範囲
    private func objects(in buffer: CVPixelBuffer) -> [CGRect] {
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
        return (request.results?.first?.salientObjects ?? []).map { flip($0.boundingBox) }
            .filter { $0.width * $0.height > 0.002 && $0.width * $0.height < 0.25 }
    }

    private func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat { hypot(r.midX - p.x, r.midY - p.y) }

    private struct Choice {
        var box: CGRect
        var person: Bool
        var label: String
        var crowd: Int
        var time = Date()
    }

    /// 誰を、または何を追うかを決める。引き金を引く前の予告と、引いたときの両方で使う。
    private func choose(_ start: TrackStart, _ buffer: CVPixelBuffer) -> Choice? {
        let middle = CGPoint(x: 0.5, y: 0.5)
        let humans = people(in: buffer, thorough: true)
        var hit: CGRect?
        var target = middle
        var isPerson = false
        switch start {
        case .point(let p):
            target = p
            hit = humans.filter { $0.contains(p) }.max { $0.width * $0.height < $1.width * $1.height }
            isPerson = hit != nil
            if hit == nil { hit = objects(in: buffer).filter { $0.contains(p) }.min { distance($0, p) < distance($1, p) } }
        case .automatic:
            // 予告した相手がいれば、それを優先する。枠がちらつかず、見えているとおりに追い始められる。
            let shown = candidate.flatMap { Date().timeIntervalSince($0.time) < 0.6 ? $0 : nil }
            func close(_ r: CGRect) -> Bool {
                guard let shown else { return false }
                return distance(r, CGPoint(x: shown.box.midX, y: shown.box.midY)) < 0.12
            }
            // 大きく、中央に近い人を選ぶ
            func weight(_ r: CGRect) -> CGFloat {
                let size: CGFloat = r.width * r.height
                let place: CGFloat = 1.2 - distance(r, middle)
                return size * place * (close(r) ? 1.5 : 1)
            }
            hit = humans.max { weight($0) < weight($1) }
            isPerson = hit != nil
            if hit == nil {
                func gap(_ r: CGRect) -> CGFloat { distance(r, middle) - (close(r) ? 0.1 : 0) }
                hit = objects(in: buffer).filter { distance($0, middle) < 0.4 }.min { gap($0) < gap($1) }
            }
        }
        let wide = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(CVPixelBufferGetHeight(buffer))
        let w: CGFloat = wide > 1 ? 0.10 : 0.17, h = w * wide * 1.3
        // 小さすぎる範囲は目印にならないので、まわりも含めて覚える
        if let r = hit, !isPerson, r.width * r.height < Self.smallest { hit = nil; target = CGPoint(x: r.midX, y: r.midY) }
        let around = CGRect(x: target.x - w / 2, y: target.y - h / 2, width: w, height: h)
        let box = (hit ?? around).intersection(Self.unit)
        guard !box.isNull, box.width > 0.01, box.height > 0.01 else { return nil }
        return Choice(box: box, person: isPerson, label: isPerson ? "人を追います" : hit != nil ? "物を追います" : "この範囲を追います", crowd: humans.count)
    }

    /// 引き金を引いたら追う相手を、引く前から枠で示す。
    func previewCandidate(_ on: Bool) {
        trackQueue.async {
            self.wantsCandidate = on
            if !on { self.hideCandidate() }
        }
    }

    private func hideCandidate() {
        candidate = nil
        DispatchQueue.main.async { if self.candidateBox != nil { self.candidateBox = nil } }
    }

    private func updateCandidate(_ buffer: CVPixelBuffer) {
        guard wantsCandidate, Date().timeIntervalSince(candidateTried) > 0.2 else { return }
        candidateTried = Date()
        guard let small = shrink(buffer, zoom: 1), let found = choose(.automatic, small) else { hideCandidate(); return }
        candidate = found
        let b = found.box
        let box = isFront ? CGRect(x: 1 - b.maxX, y: b.minY, width: b.width, height: b.height) : b
        DispatchQueue.main.async { self.candidateBox = box }
    }

    private func beginTracking(_ start: TrackStart, _ buffer: CVPixelBuffer) {
        guard let choice = choose(start, buffer) else { return }
        hideCandidate()
        person = choice.person
        let box = choice.box, label = choice.label
        lastBox = box
        lastSeen = Date()
        frameTurn = 0
        chosenAt = Date()
        following = true
        lostAt = nil
        anchor = nil
        confirmed = Date()
        let image = grayImage(buffer)
        seed(box, image, newTemplate: true)
        if person, let image {
            let b = Self.center(box)
            picker = PersonPicker(b, look: PersonPicker.look(image, b), time: Date().timeIntervalSinceReferenceDate)
        } else { picker = nil }
        record("追い始め \(label) 人\(choice.crowd)")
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

    private func updateTracking(_ buffer: CVPixelBuffer, lens: Double, zoom: Double, captured: Double) {
        // 中央を拡大して解析するのは、長いレンズで見ているのと同じ
        let focal = lens * zoom
        if let start = pending {
            pending = nil
            beginTracking(start, buffer)
            lastFocal = focal
            lastLens = lens
        }
        guard following, let image = grayImage(buffer) else { return }
        if lastFocal > 0, abs(focal / lastFocal - 1) > 0.001 { zoomedAt = Date(); rescale(focal / lastFocal, image, sameLens: abs(log(lens / max(lastLens, 1))) < 0.1) }
        lastFocal = focal
        lastLens = lens
        if settleUntil == nil { lastImage = image }
        frameTurn += 1
        if let until = settleUntil {
            // レンズを替えた直後は明るさとピントが落ち着かないので、少し待ってから覚え直す
            guard Date() >= until else {
                lastSeen = Date()
                DispatchQueue.main.async { self.onTrack?(nil, .zero, 0) }
                return
            }
            settleUntil = nil
            // カメラどうしの位置の違いで相手がずれて映るので、覚えた見た目で位置を合わせる
            let aligned = alignLenses(image)
            if let hit = template?.locate(image, aligned: aligned) {
                record(String(format: "切り替え後の位置合わせ %.2f,%.2f → %.2f,%.2f 似かた%.2f", lastBox.midX, lastBox.midY, hit.x, hit.y, hit.score))
                lastBox = CGRect(x: CGFloat(hit.x) - lastBox.width / 2, y: CGFloat(hit.y) - lastBox.height / 2, width: lastBox.width, height: lastBox.height)
            } else {
                record("相手の見た目での微調整はなし")
            }
            lastBox = enlarged(lastBox)
            let visible = lastBox.intersection(Self.unit)
            if !visible.isNull, visible.width > 0.01, visible.height > 0.01 { seed(visible, image, newTemplate: true) }
        } else if !person, lostAt == nil, zoomedAt > chosenAt, Date().timeIntervalSince(zoomedAt) > 0.4,
                  lastBox.width * lastBox.height < Self.smallest * 0.6 {
            // ゆっくり広角へズームして小さくなったとき。同じ場所のまわりまで含めて覚え直す
            chosenAt = Date()
            lastBox = enlarged(lastBox)
            let visible = lastBox.intersection(Self.unit)
            if !visible.isNull, visible.width > 0.01, visible.height > 0.01 { seed(visible, image, newTemplate: true) }
        }
        reportCount += 1
        let clock = Date().timeIntervalSinceReferenceDate
        let missing = Date().timeIntervalSince(lastSeen)

        var box: CGRect?
        var source = ""
        var crowd = 0
        if person {
            // 人は毎コマ検出し、位置と服の色から本人を選ぶ
            let humans = people(in: buffer, thorough: Date().timeIntervalSince(confirmed) > 0.15 && frameTurn % 3 == 0)
            crowd = humans.count
            let boxes = humans.map(Self.center)
            if let i = picker?.pick(boxes, looks: boxes.map { PersonPicker.look(image, $0) }, time: clock) {
                box = humans[i]
                source = "検出"
                confirmed = Date()
                anchor = (buffer, image, humans[i])
                tracker = nil
                template = nil
            } else if Date().timeIntervalSince(confirmed) > 2.5 {
                // 人と確かめられないまま追い続けると、背景を追ってしまう
                tracker = nil
                template = nil
            } else if let last = anchor {
                // 検出が途切れた瞬間に、直前のコマから見た目での追跡へ引き継ぐ
                anchor = nil
                seed(last.box, last.image, newTemplate: true)
                if let request = tracker { try? sequence.perform([request], on: last.buffer) }
            }
        }
        if box == nil, let b = followLook(buffer, image) {
            box = b
            source = "見た目"
            picker?.follow(Self.center(b))
        }

        if Date().timeIntervalSince(lastReport) > 1 {
            record(String(format: "解析 %@ 人%d 毎秒%d回 焦点%.0fmm 拡大%.1f 範囲%.2fx%.2f 映像の遅れ%.2f秒", box == nil ? "なし" : source, crowd, reportCount, lens, zoom,
                          lastBox.width, lastBox.height,
                          Date().timeIntervalSinceReferenceDate - captured))
            lastReport = Date()
            reportCount = 0
        }
        guard let found = box?.intersection(Self.unit), !found.isNull, found.width > 0.005 else {
            if lostAt == nil { lostAt = Date(); record(String(format: "見失い 位置%.2f,%.2f 人%d", lastBox.midX, lastBox.midY, crowd)) }
            let gaveUp = missing > 30
            if gaveUp { clearTracking() }
            DispatchQueue.main.async {
                self.onTrack?(nil, .zero, 0)
                self.trackNote = gaveUp ? "" : "探しています"
                if gaveUp { self.trackBox = nil; self.message = "被写体を見失いました。もう一度選んでください" }
            }
            return
        }
        if let since = lostAt { record(String(format: "再発見 %.1f秒後 %@", Date().timeIntervalSince(since), source)); lostAt = nil }
        lastBox = found
        lastSeen = Date()
        // 画面全体での位置に直す
        let z = CGFloat(zoom)
        let shownX: CGFloat = 0.5 + (found.minX - 0.5) / z
        let shownY: CGFloat = 0.5 + (found.minY - 0.5) / z
        let shown = CGRect(x: shownX, y: shownY, width: found.width / z, height: found.height / z)
        focusFollow(shown)
        let front = isFront
        let angles = FieldOfView.degrees(millimeters: focal)
        let fov = image.width > image.height ? CGSize(width: angles.long, height: angles.short) : CGSize(width: angles.short, height: angles.long)
        let text = person ? "追尾中（人）" : "追尾中"
        DispatchQueue.main.async {
            self.trackBox = front ? CGRect(x: 1 - shown.maxX, y: shown.minY, width: shown.width, height: shown.height) : shown
            self.trackNote = text
            // フロントは、上へ傾けると映る範囲が下がる
            self.onTrack?(CGPoint(x: found.midX - 0.5, y: (0.5 - found.midY) * (front ? -1 : 1)), fov, captured)
        }
    }

    /// 覚えた見た目と、Appleの追跡機能を突き合わせて追う。
    private func followLook(_ buffer: CVPixelBuffer, _ image: TrackImage) -> CGRect? {
        var look: CGRect?
        var trusted = false
        if let score = template?.update(image), let b = template?.box(in: image) {
            look = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            trusted = score > 0.75 && (template?.fidelity ?? 0) > 0.6
        }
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
            // 画面の端に張り付いたら、相手はもう外へ出ている
            if let v = vision, !CGRect(x: 0.03, y: 0.03, width: 0.94, height: 0.94).contains(CGPoint(x: v.midX, y: v.midY)) {
                vision = nil
                tracker = nil
            }
        }
        if let v = vision, let l = look {
            if distance(v, CGPoint(x: l.midX, y: l.midY)) < 0.12 { return v }
            if trusted { seed(l, image, newTemplate: false); return l }   // 背景へ流れた追跡を戻す
            template?.move(toX: v.midX, y: v.midY, in: image)
            return v
        }
        if let l = look, tracker == nil, trusted, frameTurn % 15 == 0 { seed(l, image, newTemplate: false) }
        return vision ?? look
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
        let step = max(1, max(w, h) / 480)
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
        if output is AVCaptureAudioDataOutput {
            recorder?.appendAudio(sampleBuffer)
            return
        }
        // 待機中のカメラの映像は使わない
        guard output === liveOutput || output === liveMonitor else { return }
        // そのコマが撮られた時刻
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let age = liveClock.map { (CMClockGetTime($0) - time).seconds } ?? 0
        let captured = Date().timeIntervalSinceReferenceDate - (age.isFinite ? min(max(age, 0), 3) : 0)
        if output === liveOutput { keep(sampleBuffer, time, captured) }
        guard output === liveMonitor, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        renderer.show(buffer)
        frameCount += 1
        // 追尾の計算が録画を待たせないよう、別のキューで1コマずつ行う
        guard !analyzing else { return }
        analyzing = true
        let histogramTurn = frameCount - lastHistogram >= 6
        if histogramTurn { lastHistogram = frameCount }
        let focal = liveMillimeters * Double(liveDevice?.videoZoomFactor ?? 1)
        trackQueue.async {
            if self.pending != nil || self.following {
                self.updateCrop(focal, buffer)
                let zoom = self.crop
                if let small = self.shrink(buffer, zoom: zoom) { self.updateTracking(small, lens: focal, zoom: zoom, captured: captured) }
            } else {
                self.updateCandidate(buffer)
            }
            if histogramTurn { self.updateHistogram(buffer) }
            self.frameQueue.async { self.analyzing = false }
        }
    }

    /// 録画と写真に残す。手ブレ補正を使うと、ここに届くのは1秒ほど前に撮られたコマになる。
    private func keep(_ sample: CMSampleBuffer, _ time: CMTime, _ captured: Double) {
        if let recorder, captured >= recordFrom {
            if let until = recordUntil, captured >= until {
                recordUntil = nil
                queue.async { if self.stopping { self.endRecording() } }
            }
            // 2倍の速さで撮っているときは、1コマおきに残す
            if frameGap == 0 || !lastKept.isValid || abs((time - lastKept).seconds) > frameGap {
                lastKept = time
                _ = recorder.appendVideo(sample)
            }
            if recorder.error != nil { queue.async { if self.recording { self.endRecording() } } }
        }
        if let wanted = photoTimes.first, captured >= wanted, recorder?.paused != true, let buffer = CMSampleBufferGetImageBuffer(sample) {
            photoTimes.removeFirst()
            savePhoto(buffer)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === liveOutput { recorder?.noteDrop() }
    }
}
