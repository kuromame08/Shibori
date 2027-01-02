import CoreBluetooth
import Foundation

/// Osmo Mobile 7P とのBluetooth通信。DJI公式の仕様ではない。
final class Gimbal: NSObject, ObservableObject {
    enum Status: Equatable { case off, searching, connecting, connected, failed(String) }
    enum LearnStep: Equatable { case none, idle, tele, pause, wide, press }

    @Published private(set) var status = Status.off
    @Published private(set) var name = ""
    @Published private(set) var frameCount = 0
    @Published private(set) var byteCount = 0
    @Published private(set) var mapping: WheelMapping?
    @Published private(set) var button: ButtonMapping?
    @Published private(set) var learnedTrigger: ButtonMapping?
    @Published private(set) var learnStep = LearnStep.none
    @Published private(set) var learnResult: String?
    /// 画面の再描画を増やさないよう、変更は通知しない
    private var changes = ChangeLog()
    private let launched = Date()
    private let previousLog = UserDefaults.standard.string(forKey: "lastLog") ?? ""
    private var lastTrackNote = Date.distantPast
    @Published private(set) var hasLog = false
    @Published var trackingEnabled = false { didSet { if !trackingEnabled { halt() } else { resetAxes(); direction.reset(); yawStall = StallGuard(); pitchStall = StallGuard() } } }
    @Published var invertYaw = UserDefaults.standard.bool(forKey: "invertYaw") { didSet { UserDefaults.standard.set(invertYaw, forKey: "invertYaw"); directionChecked = false } }
    @Published var invertPitch = UserDefaults.standard.bool(forKey: "invertPitch") { didSet { UserDefaults.standard.set(invertPitch, forKey: "invertPitch"); directionChecked = false } }

    @Published private(set) var gimbalType: UInt8?
    /// 録画ボタンと引き金を使う。Osmo Mobile 7と判明した場合は自動で有効になる。
    @Published var useButtons = UserDefaults.standard.bool(forKey: "useButtons") { didSet { UserDefaults.standard.set(useButtons, forKey: "useButtons") } }
    @Published var notice: String?

    var onWheel: ((Int) -> Void)?
    /// 1=望遠へ動かし続ける、-1=広角へ、0=停止
    var onZoomDrive: ((Int) -> Void)?
    /// ホイールを押し込んだとき
    var onPress: (() -> Void)?
    /// 引数は、2回押しなら true
    var onRecordButton: ((Bool) -> Void)?
    var onTrigger: (() -> Void)?
    /// 検算の合うデータを受信できたときだけ命令を送る。
    var canSend: Bool { status == .connected && frameCount > 0 && writer != nil }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    @Published private var writer: CBCharacteristic?
    private var parser = DUMLParser()
    private var totals = (bytes: 0, frames: 0)
    private var lastPublish = Date.distantPast
    private var learner = WheelLearner()
    private var buttonLearner = ButtonLearner()
    private var wasPressed = false
    private var triggerDown = false
    private var lastTrigger = Date.distantPast
    private var lastAim = Date.distantPast
    private var lastPress = Date.distantPast
    private var sequence: UInt16 = 0
    private var target: (yaw: Double, pitch: Double) = (0, 0)
    private var lastTarget = Date.distantPast
    private var sendTimer: Timer?
    private var searchTimer: Timer?
    private var lastHandle: HandleReport?
    private var direction = DirectionGuard()
    private var directionChecked = UserDefaults.standard.bool(forKey: "directionChecked") { didSet { UserDefaults.standard.set(directionChecked, forKey: "directionChecked") } }
    /// 測った反応
    @Published private(set) var response: Response?
    @Published private(set) var measuring = false
    @Published private(set) var measureResult: String?
    private var samples: [(time: Double, angle: Double)] = []      // 撮られた時刻と、映像から分かった首の向き
    private var orders: [(time: Double, speed: Double)] = []       // 命令した時刻と速さ
    private var measureTimer: Timer?
    private var measureSwing = 12.0          // 測るときの速さ（度/秒）
    private var yawAxis = AxisController()
    private var pitchAxis = AxisController()
    private var yawStall = StallGuard()
    private var pitchStall = StallGuard()
    private var outbox: [Data] = []          // 送りかけの命令
    private var inFlight = false
    private var sent = 0
    private var skipped = 0
    private var aimCount = 0
    private static let service = CBUUID(string: "FFF0")

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: "button") { button = try? JSONDecoder().decode(ButtonMapping.self, from: d) }
        if let d = UserDefaults.standard.data(forKey: "trigger") { learnedTrigger = try? JSONDecoder().decode(ButtonMapping.self, from: d) }
        if let d = UserDefaults.standard.data(forKey: "response2") { response = try? JSONDecoder().decode(Response.self, from: d) }
        if let d = UserDefaults.standard.data(forKey: "wheel") { mapping = try? JSONDecoder().decode(WheelMapping.self, from: d) }
    }

    // MARK: 接続

    func connect() {
        status = .searching
        if let central {
            if central.state == .poweredOn { search() }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func disconnect() {
        halt()
        searchTimer?.invalidate()
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        reset()
        status = .off
    }

    private func reset() {
        sendTimer?.invalidate()
        sendTimer = nil
        peripheral = nil
        writer = nil
        outbox = []
        inFlight = false
        parser = DUMLParser()
        totals = (0, 0)
        frameCount = 0
        byteCount = 0
        learnStep = .none
        gimbalType = nil
        lastHandle = nil
        onZoomDrive?(0)
    }

    private func search() {
        guard let central else { return }
        // iPhoneの設定で接続済みの場合は検索に出てこない
        if let known = central.retrieveConnectedPeripherals(withServices: [Self.service]).first { open(known); return }
        central.scanForPeripherals(withServices: nil)
        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            guard let self, self.status == .searching else { return }
            self.central?.stopScan()
            self.status = .failed("見つかりません。DJI Mimoを完全に終了し、iPhoneの設定のBluetoothで7Pの登録を解除してから、ジンバルの電源を入れ直してください")
        }
    }

    private func open(_ p: CBPeripheral) {
        central?.stopScan()
        searchTimer?.invalidate()
        peripheral = p
        p.delegate = self
        name = p.name ?? "Osmo Mobile"
        status = .connecting
        central?.connect(p)
    }

    // MARK: ホイールの学習

    func learn() {
        learner = WheelLearner()
        learnResult = nil
        learnStep = .idle
        note("学習開始")
        advance(after: 3, to: .tele)
        advance(after: 9, to: .pause)
        advance(after: 11, to: .wide)
        DispatchQueue.main.asyncAfter(deadline: .now() + 17) { [weak self] in
            guard let self, self.learnStep == .wide else { return }
            self.learnStep = .none
            if let found = self.learner.result() {
                self.mapping = found
                if let d = try? JSONEncoder().encode(found) { UserDefaults.standard.set(d, forKey: "wheel") }
                self.learnResult = "ホイールを覚えました。回すとズームします"
                self.note("学習成功 \(found)")
            } else {
                self.note("学習失敗")
                self.learnResult = self.frameCount == 0
                    ? "ジンバルからデータが届いていません"
                    : "7Pから回転の信号が届いていません"
            }
        }
    }

    /// 覚えた引き金。まだなら、形式が分かっている機種では既定の位置を使う。
    private var trigger: ButtonMapping? {
        learnedTrigger ?? (gimbalType == HandleReport.om7Type || gimbalType == HandleReport.om7pType ? .trigger : nil)
    }

    func learnButton(trigger forTrigger: Bool = false) {
        buttonLearner = ButtonLearner()
        learner = WheelLearner()
        learnResult = nil
        learnStep = .idle
        note(forTrigger ? "引き金の学習開始" : "押し込みの学習開始")
        advance(after: 3, to: .press)
        DispatchQueue.main.asyncAfter(deadline: .now() + 11) { [weak self] in
            guard let self, self.learnStep == .press else { return }
            self.learnStep = .none
            if let found = self.buttonLearner.result() {
                if forTrigger { self.learnedTrigger = found } else { self.button = found }
                if let d = try? JSONEncoder().encode(found) { UserDefaults.standard.set(d, forKey: forTrigger ? "trigger" : "button") }
                self.note("学習成功 \(found)")
                self.learnResult = forTrigger ? "引き金を覚えました。引くと追尾が始まり、もう一度引くと止まります"
                    : "押し込みを覚えました。押すとレンズが切り替わります"
            } else {
                self.note("学習失敗")
                self.learnResult = "信号を見つけられませんでした。受信ログを送ってください"
            }
        }
    }

    /// 受信ログに出来事を書き足す
    func note(_ text: String) { changes.note("# " + text, time: Date().timeIntervalSince(launched)) }

    var logText: String {
        let type = gimbalType.map { String(format: "0x%02X", $0) } ?? "不明"
        return "Shibori 0.10.0 / 機種 \(type) / 受信 \(totals.bytes)バイト \(totals.frames)件 / 破損 \(parser.badFrames)件\n"
            + "左右反転 \(invertYaw) 上下反転 \(invertPitch) ボタン \(useButtons) "
            + (response.map { String(format: "反応 %.2f+%.2f秒 %.2f倍\n", $0.delay, $0.lag, $0.ratio) } ?? "反応は未測定\n")
            + changes.lines.joined(separator: "\n")
            + (previousLog.isEmpty ? "" : "\n\n===== 前回の起動 =====\n" + previousLog)
    }

    var hasPreviousLog: Bool { !previousLog.isEmpty }

    /// アプリを閉じてもログが残るようにする
    func saveLog() { if !changes.lines.isEmpty { UserDefaults.standard.set(changes.lines.suffix(800).joined(separator: "\n"), forKey: "lastLog") } }

    private func advance(after s: Double, to step: LearnStep) {
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self, self.learnStep != .none else { return }
            self.learnStep = step
        }
    }

    private func received(_ data: Data) {
        totals.bytes += data.count
        for f in parser.feed([UInt8](data)) {
            totals.frames += 1
            if f.commandSet == 0x04, f.command == 0x05, trackingEnabled || measuring, let h = gimbalHeading(f.payload) {
                note(String(format: "7Pの向き 左右%.1f 上下%.1f 送信%d 見送り%d", h.yaw, h.pitch, sent, skipped))
                sent = 0
                skipped = 0
                let now = Date().timeIntervalSinceReferenceDate
                if yawStall.report(h.yaw, time: now) { note("左右はこれ以上動けない") }
                if pitchStall.report(h.pitch, time: now) { note("上下はこれ以上動けない") }
            }
            changes.add(f, phase: "\(learnStep)", time: Date().timeIntervalSince(launched))
            switch learnStep {
            case .pause: break
            case .idle:
                learner.add(f, phase: .idle)
                buttonLearner.add(f, pressing: false)
            case .press: buttonLearner.add(f, pressing: true)
            case .tele: learner.add(f, phase: .tele)
            case .wide: learner.add(f, phase: .wide)
            case .none:
                if f.commandSet == 0x04, f.command == 0x1C, let type = f.payload.first, type != gimbalType {
                    gimbalType = type
                    if type == HandleReport.om7Type || UserDefaults.standard.object(forKey: "useButtons") == nil { useButtons = true }
                }
                if let now = button?.isPressed(f) {
                    if now, !wasPressed, Date().timeIntervalSince(lastPress) > 0.3 {
                        lastPress = Date()
                        onPress?()
                    }
                    wasPressed = now
                }
                if let now = trigger?.isPressed(f) {
                    if now, !triggerDown, Date().timeIntervalSince(lastTrigger) > 0.6 {
                        lastTrigger = Date()
                        // 2回引くと7Pが正面へ向き直すので、終わるのを待ってから追い始める
                        let twice = HandleReport(f)?.triggerGesture == true
                        note(twice ? "引き金2回" : "引き金")
                        if twice, !trackingEnabled {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                                guard let self, !self.trackingEnabled else { return }
                                self.onTrigger?()
                            }
                        } else { onTrigger?() }
                    }
                    triggerDown = now
                }
                if let d = mapping?.direction(of: f) { onWheel?(d) }
                if useButtons, let report = HandleReport(f) { handle(report) }
            }
        }
        if Date().timeIntervalSince(lastPublish) > 0.5 {
            lastPublish = Date()
            byteCount = totals.bytes
            frameCount = totals.frames
            if !hasLog { hasLog = true }
        }
    }

    /// 押し始めの1回だけ反応する。
    private func handle(_ r: HandleReport) {
        let last = lastHandle
        lastHandle = r
        if r.recordTwice, last?.recordTwice != true { onRecordButton?(true) }
        else if r.record, last?.record != true { onRecordButton?(false) }
        guard mapping == nil, r.zoom != last?.zoom, let zoom = r.zoom else { return }
        switch zoom {
        case .teleHold: onZoomDrive?(1)
        case .wideHold: onZoomDrive?(-1)
        case .teleRelease, .wideRelease: onZoomDrive?(0)
        case .teleClick: for _ in 0..<5 { onWheel?(1) }
        case .wideClick: for _ in 0..<5 { onWheel?(-1) }
        }
    }

    // MARK: 首振り

    /// 追尾のずれ（画面の大きさを1とする）と画角（度）を受け取る。nilは見失い。
    func aim(_ offset: CGPoint?, fov: CGSize, captured: Double) {
        let now = Date().timeIntervalSinceReferenceDate
        if measuring {
            // 首が右へ向くと、止まっている物は画面の左へ動く
            if let offset {
                // 望遠では画面から外れないよう、小さく振る
                if samples.isEmpty { measureSwing = min(12, Double(fov.width) / 4) }
                samples.append((captured, -Double(offset.x * fov.width)))
            }
            return
        }
        guard trackingEnabled else { return }
        guard let offset else {
            // 見失ってもすぐには止めず、居場所を見込んで動かす
            if Date().timeIntervalSince(lastAim) < 1.8 {
                drive(yaw: yawAxis.coast(time: now), pitch: pitchAxis.coast(time: now))
            } else {
                target = (0, 0)
                resetAxes()
            }
            return
        }
        if Date().timeIntervalSince(lastAim) > 1.8 { resetAxes() }
        lastAim = Date()
        aimCount += 1
        var yaw = yawAxis.update(error: Double(offset.x * fov.width), time: now, captured: captured)
        var pitch = pitchAxis.update(error: Double(offset.y * fov.height), time: now, captured: captured)
        // 限界に当たっている向きには押し続けず、計算も積み上げない
        if yawStall.stops(yaw, time: now) { yaw = 0; yawAxis = AxisController(maxSpeed: 90, response: response) }
        if pitchStall.stops(pitch, time: now) { pitch = 0; pitchAxis = AxisController(maxSpeed: 50, response: response) }
        if !directionChecked {
            switch direction.check(error: Double(hypot(offset.x, offset.y)), moving: yaw != 0 || pitch != 0, time: now) {
            case .watching: break
            case .correct:
                directionChecked = true
                note("首振りの向きを確認")
            case .wrong:
                // 速く動く相手でも離れることがあるので、止めずに知らせるだけにする
                directionChecked = true
                note("向きが逆の疑い")
                notice = "追尾で相手から離れていくときは、設定の「首振りテスト」で向きを確かめてください"
            }
        }
        let gap = Date().timeIntervalSince(lastTrackNote)
        if gap > 0.5 {
            note(String(format: "追尾 ずれ %.2f,%.2f 速度 %.0f,%.0f 画角 %.0f 毎秒%.0f回", offset.x, offset.y, yaw, pitch, fov.width, Double(aimCount) / gap))
            lastTrackNote = Date()
            aimCount = 0
        }
        drive(yaw: yaw, pitch: pitch)
    }

    /// 動作確認用に1秒だけ右か上へゆっくり動かす
    func nudge(up: Bool = false) {
        for i in 0..<10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.1) { [weak self] in self?.drive(yaw: up ? 0 : 8, pitch: up ? 8 : 0) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.halt() }
    }

    private func resetAxes() {
        yawAxis = AxisController(maxSpeed: 90, response: response)
        pitchAxis = AxisController(maxSpeed: 50, response: response)
    }

    /// 止まった物を映したまま左右に少し振り、反応の遅れと速さを測る。
    func measure() {
        guard canSend, !measuring else { return }
        trackingEnabled = false
        samples = []
        orders = []
        measureResult = nil
        measuring = true
        note("反応の測定開始")
        let start = Date()
        measureTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let t = Date().timeIntervalSince(start)
            if t > 8.5 || !self.canSend { timer.invalidate(); self.finishMeasuring(); return }
            let swing = self.measureSwing
            let speed = t < 1 ? 0 : t < 2 ? swing : t < 4.5 ? 0 : t < 5.5 ? -swing : 0
            self.orders.append((Date().timeIntervalSinceReferenceDate, speed))
            self.drive(yaw: speed, pitch: 0)
        }
    }

    private func finishMeasuring() {
        halt()
        measuring = false
        // 映像が撮られた時刻に、どの速さを命令していたかを組にする
        var i = 0
        let data = samples.compactMap { s -> Response.Sample? in
            guard let first = orders.first, s.time >= first.time else { return nil }
            while i + 1 < orders.count, orders[i + 1].time <= s.time { i += 1 }
            return Response.Sample(time: s.time, command: orders[i].speed, angle: s.angle)
        }
        samples = []
        orders = []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Response.fit(data)
            DispatchQueue.main.async { self?.accept(found, count: data.count) }
        }
    }

    private func accept(_ found: Response?, count: Int) {
        guard var r = found else {
            note("反応の測定失敗 \(count)件")
            measureResult = "測れませんでした。模様のはっきりした動かない物を画面の中央に映して、もう一度試してください"
            return
        }
        note(String(format: "反応の測定結果 遅れ%.2f秒 立ち上がり%.2f秒 速さ%.2f倍 %d件", r.delay, r.lag, r.ratio, count))
        if r.ratio < 0 {
            invertYaw.toggle()
            r.ratio = -r.ratio
            note("左右の向きを直した")
        }
        response = r
        if let d = try? JSONEncoder().encode(r) { UserDefaults.standard.set(d, forKey: "response2") }
        measureResult = String(format: "遅れ %.2f秒、速さ %.0f%%。この値で追尾します", r.total, r.ratio * 100)
    }

    private func drive(yaw: Double, pitch: Double) {
        guard canSend else { return }
        target = (invertYaw ? -yaw : yaw, invertPitch ? -pitch : pitch)
        lastTarget = Date()
        guard sendTimer == nil else { return }
        sendTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func tick() {
        // 映像からの更新が途切れたら必ず止める
        let stale = Date().timeIntervalSince(lastTarget) > 0.3
        if stale { target = (0, 0) }
        send(yaw: target.yaw, pitch: target.pitch)
        if stale { sendTimer?.invalidate(); sendTimer = nil }
    }

    func halt() {
        target = (0, 0)
        // tick が停止の命令をしばらく送ってから終わる
        lastTarget = Date()
    }

    private func send(yaw: Double, pitch: Double) {
        guard canSend, let peripheral, let writer else { return }
        // 前の命令を送り終えるまで次を作らない。溜めると古い命令が後から実行され、首が揺れる。
        guard outbox.isEmpty, !inFlight else { skipped += 1; flush(); return }
        sequence &+= 1
        sent += 1
        yawStall.push(yaw * (invertYaw ? -1 : 1), seconds: 0.04)
        pitchStall.push(pitch * (invertPitch ? -1 : 1), seconds: 0.04)
        let bytes = DUML.speed(yaw: yaw, pitch: pitch, sequence: sequence)
        let type: CBCharacteristicWriteType = writer.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let limit = max(20, peripheral.maximumWriteValueLength(for: type))
        for start in stride(from: 0, to: bytes.count, by: limit) {
            outbox.append(Data(bytes[start..<min(start + limit, bytes.count)]))
        }
        flush()
    }

    private func flush() {
        guard let peripheral, let writer else { outbox = []; return }
        let quick = writer.properties.contains(.writeWithoutResponse)
        while let next = outbox.first {
            if quick { guard peripheral.canSendWriteWithoutResponse else { return } } else if inFlight { return }
            outbox.removeFirst()
            if !quick { inFlight = true }
            peripheral.writeValue(next, for: writer, type: quick ? .withoutResponse : .withResponse)
        }
    }
}

extension Gimbal: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: if status == .searching { search() }
        case .unauthorized: status = .failed("Bluetoothが許可されていません。設定アプリの「Shibori」で許可してください")
        case .poweredOff: reset(); status = .failed("Bluetoothがオフです")
        default: break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let label = (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? "").lowercased()
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let looksRight = label.contains("osmo") || label.contains("dji") || label.hasPrefix("om")
        guard status == .searching, looksRight || (services.contains(Self.service) && label.isEmpty) else { return }
        open(p)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([Self.service]) }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        reset()
        status = .failed("接続できませんでした: \(error?.localizedDescription ?? "")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard status != .off else { return }
        reset()
        status = .failed("接続が切れました")
    }
}

extension Gimbal: CBPeripheralDelegate {
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == Self.service }) else {
            central?.cancelPeripheralConnection(p)
            reset()
            status = .failed("ジンバルの通信機能が見つかりません。DJI Mimoを終了してからやり直してください")
            return
        }
        p.discoverCharacteristics(nil, for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            let isWriter = c.uuid == CBUUID(string: "FFF5")
            if isWriter { writer = c }
            if isWriter || c.uuid == CBUUID(string: "FFF4"), c.properties.contains(.notify) { p.setNotifyValue(true, for: c) }
        }
        status = .connected
        if let writer {
            let quick = writer.properties.contains(.writeWithoutResponse)
            note("送信方法 \(quick ? "応答なし" : "応答あり") 1回\(p.maximumWriteValueLength(for: quick ? .withoutResponse : .withResponse))バイト")
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { flush() }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        inFlight = false
        flush()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let data = c.value { received(data) }
    }
}
