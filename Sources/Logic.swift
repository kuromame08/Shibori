import Foundation

// カメラやBluetoothに依存しない計算。Tests/main.swift から単体で検証する。

// MARK: - 露出の固定

enum ExposureParam: Int, CaseIterable { case aperture, shutter, iso }

enum ExposureSolver {
    /// 希望する固定の組み合わせを、端末が対応する組み合わせへ最小の変更で寄せる。
    /// pinned は今ユーザーが触った項目で、その固定/オートは必ず守る。
    static func resolve(desired: Set<ExposureParam>, pinned: ExposureParam,
                        recency: [ExposureParam],
                        isSupported: (Set<ExposureParam>) -> Bool) -> Set<ExposureParam>? {
        let wantLocked = desired.contains(pinned)
        var candidates: [(set: Set<ExposureParam>, cost: Int)] = []
        for mask in 0..<8 {
            var set = Set<ExposureParam>()
            for p in ExposureParam.allCases where mask & (1 << p.rawValue) != 0 { set.insert(p) }
            guard set.contains(pinned) == wantLocked else { continue }
            var cost = 0
            for p in desired.subtracting(set) {
                // 最近触った項目ほど外しにくくする
                let age = recency.firstIndex(of: p) ?? 3
                cost += 10 + (3 - min(age, 3))
            }
            cost += set.subtracting(desired).count * 12
            candidates.append((set, cost))
        }
        candidates.sort { $0.cost < $1.cost }
        return candidates.first { isSupported($0.set) }?.set
    }
}

enum Scale {
    /// F値の目盛り。1/10段きざみに、端末の推奨値を加える。
    static func apertures(min lo: Double, max hi: Double, stops: [Double]) -> [Double] {
        guard lo > 0, hi > lo else { return [lo] }
        var out = stops.filter { $0 >= lo && $0 <= hi } + [lo, hi]
        var n = lo
        while n < hi {
            if !out.contains(where: { abs($0 / n - 1) < 0.018 }) { out.append(n) }
            n *= pow(2, 0.05)
        }
        return Array(Set(out)).sorted()
    }

    static func isos(min lo: Double, max hi: Double) -> [Double] {
        let base: [Double] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640,
                              800, 1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
        return Array(Set(base.filter { $0 >= lo && $0 <= hi } + [lo, hi])).sorted()
    }

    static let angles: [Double] = [5.6, 11.2, 22.5, 45, 60, 72, 90, 108, 120, 144, 150, 172.8, 180, 216, 240, 270, 300, 330, 360]

    static func seconds(angle: Double, fps: Double) -> Double { angle / 360 / fps }

    static func nearest(_ v: Double, in list: [Double]) -> Int {
        list.indices.min { abs(list[$0] - v) < abs(list[$1] - v) } ?? 0
    }
}

// MARK: - LUT (.cube)

struct CubeLUT {
    let size: Int
    let rgba: [Float]

    enum ParseError: Error { case notCube }

    init(text: String) throws {
        var n = 0
        var values: [Float] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if parts[0] == "LUT_3D_SIZE", parts.count > 1 { n = Int(parts[1]) ?? 0; continue }
            guard parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2])
            else { continue }
            values += [r, g, b, 1]
        }
        guard (2...65).contains(n), values.count == n * n * n * 4 else { throw ParseError.notCube }
        size = n
        rgba = values
    }
}

// MARK: - DJIのBluetoothフレーム（DUML、非公式）

struct DUMLFrame: Equatable {
    var sender: UInt8
    var receiver: UInt8
    var sequence: UInt16
    var flags: UInt8
    var commandSet: UInt8
    var command: UInt8
    var payload: [UInt8]
}

enum DUML {
    static func crc8<S: Sequence>(_ bytes: S) -> UInt8 where S.Element == UInt8 {
        var crc: UInt8 = 0x77
        for b in bytes {
            crc ^= b
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0x8C : crc >> 1 }
        }
        return crc
    }

    static func crc16<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0x3692
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0x8408 : crc >> 1 }
        }
        return crc
    }

    static func encode(_ f: DUMLFrame) -> [UInt8] {
        let length = 13 + f.payload.count
        var out: [UInt8] = [0x55, UInt8(length & 0xFF), UInt8((length >> 8) & 0x03) | 0x04]
        out.append(crc8(out))
        out += [f.sender, f.receiver, UInt8(f.sequence & 0xFF), UInt8(f.sequence >> 8),
                f.flags, f.commandSet, f.command]
        out += f.payload
        let crc = crc16(out)
        out += [UInt8(crc & 0xFF), UInt8(crc >> 8)]
        return out
    }

    /// 首振りの速度命令。単位は 0.1度/秒。
    /// duration は 0.1秒単位の継続時間で、次の命令が来なければジンバルが自分で止まる。
    static func speed(yaw: Double, pitch: Double, duration: UInt8 = 2, sequence: UInt16) -> [UInt8] {
        func le(_ v: Double) -> [UInt8] {
            let i = UInt16(bitPattern: Int16(max(-900, min(900, (v * 10).rounded()))))
            return [UInt8(i & 0xFF), UInt8(i >> 8)]
        }
        return encode(DUMLFrame(sender: 0x02, receiver: 0x04, sequence: sequence, flags: 0,
                                commandSet: 0x04, command: 0x0C,
                                payload: le(yaw) + le(0) + le(pitch) + [0x80, duration]))
    }
}

/// 分割して届くBluetoothデータからフレームを切り出す。
struct DUMLParser {
    private var buffer: [UInt8] = []
    private(set) var badFrames = 0

    mutating func feed(_ data: [UInt8]) -> [DUMLFrame] {
        buffer += data
        var frames: [DUMLFrame] = []
        while let start = buffer.firstIndex(of: 0x55) {
            if start > 0 { buffer.removeFirst(start) }
            guard buffer.count >= 4 else { return frames }
            let length = Int(buffer[1]) | (Int(buffer[2] & 0x03) << 8)
            guard length >= 13, DUML.crc8(buffer[0..<3]) == buffer[3] else { buffer.removeFirst(); continue }
            guard buffer.count >= length else { return frames }
            let b = Array(buffer[0..<length])
            let crc = UInt16(b[length - 2]) | (UInt16(b[length - 1]) << 8)
            guard DUML.crc16(b[0..<(length - 2)]) == crc else {
                badFrames += 1
                buffer.removeFirst()
                continue
            }
            frames.append(DUMLFrame(sender: b[4], receiver: b[5],
                                    sequence: UInt16(b[6]) | (UInt16(b[7]) << 8),
                                    flags: b[8], commandSet: b[9], command: b[10],
                                    payload: Array(b[11..<(length - 2)])))
            buffer.removeFirst(length)
        }
        buffer.removeAll()
        return frames
    }
}

// MARK: - 手元の操作（04/57）

/// ハンドルの操作を知らせるメッセージ。ビットの割り当てはOsmo Mobile 7での実測値として公開されているもの。
/// 7Pで同じとは限らないため、機種番号が一致するか、ユーザーが有効にしたときだけ使う。
struct HandleReport: Equatable {
    enum Zoom: Equatable { case teleHold, teleRelease, teleClick, wideHold, wideRelease, wideClick }
    static let om7Type: UInt8 = 0x6A
    static let om7pType: UInt8 = 0x69
    var record: Bool
    /// 録画ボタンの2回押し。7Pが自分で判定し、1回押しとは別の信号で送ってくる。
    var recordTwice: Bool
    var trigger: Bool
    /// 引き金の2度押しや長押し。ジンバル自身が処理する。
    var triggerGesture: Bool
    var zoom: Zoom?

    init?(_ f: DUMLFrame) {
        guard Self.matches(f) else { return nil }
        let b4 = f.payload[4], b5 = f.payload[5], b6 = f.payload[6]
        record = b6 & 0x08 != 0
        recordTwice = b6 & 0x10 != 0
        trigger = b4 & 0x10 != 0
        triggerGesture = b4 & 0x60 != 0
        let teleEvent = b4 & 0x80 != 0, wideEvent = b5 & 0x04 != 0
        if b5 & 0x03 != 0 { zoom = teleEvent ? .teleRelease : .teleHold }
        else if teleEvent { zoom = .teleClick }
        else if b5 & 0x18 != 0 { zoom = wideEvent ? .wideRelease : .wideHold }
        else { zoom = wideEvent ? .wideClick : nil }
    }

    static func matches(_ f: DUMLFrame) -> Bool { f.commandSet == 0x04 && f.command == 0x57 && f.payload.count >= 7 }
}

// MARK: - ホイールの学習

struct WheelMapping: Codable, Equatable {
    var commandSet: UInt8
    var command: UInt8
    var length: Int
    var offset: Int
    var rest: UInt8
    /// 回す向きが符号で表される場合に使う
    var teleIsPositive: Bool?
    /// 向きごとに決まった値が来る場合に使う
    var teleValues: [UInt8] = []
    var wideValues: [UInt8] = []
    /// 向きごとに別のビットが立つ場合に使う
    var teleButton: ButtonMapping?
    var wideButton: ButtonMapping?

    /// +1=望遠側、-1=広角側、nil=ホイール以外
    func direction(of f: DUMLFrame) -> Int? {
        if let teleButton, let wideButton {
            if teleButton.isPressed(f) == true { return 1 }
            return wideButton.isPressed(f) == true ? -1 : nil
        }
        guard f.commandSet == commandSet, f.command == command, f.payload.count == length else { return nil }
        let value = f.payload[offset]
        if value == rest { return nil }
        if let teleIsPositive {
            return (Int8(bitPattern: value &- rest) > 0) == teleIsPositive ? 1 : -1
        }
        return teleValues.contains(value) ? 1 : wideValues.contains(value) ? -1 : nil
    }
}

/// 「触らない→望遠側に回す→広角側に回す」の記録を比べて、ホイールを表すバイトを探す。
struct WheelLearner {
    enum Phase: Int { case idle, tele, wide }
    private struct Key: Hashable { var set: UInt8; var command: UInt8; var length: Int }
    private var samples: [Phase: [Key: [[UInt8]]]] = [:]

    mutating func add(_ f: DUMLFrame, phase: Phase) {
        guard f.flags & 0x80 == 0 else { return }   // こちらの命令への返事
        let key = Key(set: f.commandSet, command: f.command, length: f.payload.count)
        samples[phase, default: [:]][key, default: []].append(f.payload)
    }

    func result() -> WheelMapping? {
        guard let tele = samples[.tele], let wide = samples[.wide] else { return nil }
        var best: (mapping: WheelMapping, score: Int)?
        for (key, up) in tele {
            guard let down = wide[key] else { continue }
            // 姿勢と電池の通知は、ホイールと関係なく変わる
            if (key.set == 0x04 && key.command == 0x05) || (key.set == 0x05 && key.command == 0x06) { continue }
            let idle = samples[.idle]?[key] ?? []
            if !idle.isEmpty && idle.count < 10 { continue }
            // 04/57 の先頭4バイトはジョイスティック
            let first = key.set == 0x04 && key.command == 0x57 && key.length >= 7 ? 4 : 0
            for i in stride(from: first, to: key.length, by: 1) {
                let restValues = Set(idle.map { $0[i] })
                guard restValues.count <= 1 else { continue }
                let rest = restValues.first ?? 0
                let u = up.map { $0[i] }.filter { $0 != rest }
                let d = down.map { $0[i] }.filter { $0 != rest }
                guard !u.isEmpty, !d.isEmpty else { continue }
                var m = WheelMapping(commandSet: key.set, command: key.command, length: key.length, offset: i, rest: rest)
                // 切り替え時の回しすぎが少し混ざっても判定できるよう、多数決にする
                let up01 = Double(u.filter { Int8(bitPattern: $0 &- rest) > 0 }.count) / Double(u.count)
                let down01 = Double(d.filter { Int8(bitPattern: $0 &- rest) > 0 }.count) / Double(d.count)
                var score = min(u.count, d.count) * 2
                if (up01 >= 0.85 && down01 <= 0.15) || (up01 <= 0.15 && down01 >= 0.85) {
                    m.teleIsPositive = up01 > 0.5
                    score += 1
                } else if Set(u).count <= 8, Set(d).count <= 8 {
                    // 向きごとに片寄って現れる値だけを使い、両方に出る値は無視する
                    func share(_ v: UInt8, _ list: [UInt8]) -> Double {
                        Double(list.filter { $0 == v }.count) / Double(list.count)
                    }
                    m.teleValues = Set(u).filter { share($0, u) > 4 * share($0, d) }.sorted()
                    m.wideValues = Set(d).filter { share($0, d) > 4 * share($0, u) }.sorted()
                    guard !m.teleValues.isEmpty, !m.wideValues.isEmpty else { continue }
                    score = min(u.filter { m.teleValues.contains($0) }.count, d.filter { m.wideValues.contains($0) }.count) * 2
                } else { continue }
                if score > (best?.score ?? 0) { best = (m, score) }
            }
        }
        if let best { return best.mapping }
        // 望遠と広角が別々のビットで届く場合
        guard let t = exclusiveBit(.tele, not: .wide), let w = exclusiveBit(.wide, not: .tele) else { return nil }
        return WheelMapping(commandSet: t.commandSet, command: t.command, length: t.length, offset: t.offset, rest: t.rest,
                            teleButton: t, wideButton: w)
    }

    /// 片方に回したときだけ立つビットを探す。
    private func exclusiveBit(_ phase: Phase, not other: Phase) -> ButtonMapping? {
        var best: (mapping: ButtonMapping, count: Int)?
        for (key, list) in samples[phase] ?? [:] {
            if (key.set == 0x04 && key.command == 0x05) || (key.set == 0x05 && key.command == 0x06) { continue }
            let idle = samples[.idle]?[key] ?? []
            if !idle.isEmpty && idle.count < 10 { continue }
            let opposite = samples[other]?[key] ?? []
            let first = key.set == 0x04 && key.command == 0x57 && key.length >= 7 ? 4 : 0
            for i in stride(from: first, to: key.length, by: 1) {
                let restValues = Set(idle.map { $0[i] })
                guard restValues.count <= 1 else { continue }
                let rest = restValues.first ?? 0
                for bit in 0..<8 {
                    let mask = UInt8(1) << UInt8(bit)
                    let on = list.filter { ($0[i] ^ rest) & mask != 0 }.count
                    let off = opposite.filter { ($0[i] ^ rest) & mask != 0 }.count
                    guard on >= 2, Double(off) <= Double(on) * 0.25, on > (best?.count ?? 0) else { continue }
                    best = (ButtonMapping(commandSet: key.set, command: key.command, length: key.length,
                                          offset: i, rest: rest, mask: mask), on)
                }
            }
        }
        return best?.mapping
    }
}

// MARK: - ボタンの学習

struct ButtonMapping: Codable, Equatable {
    /// Osmo Mobile 7の引き金。7Pも同じ形式で届く。
    static let trigger = ButtonMapping(commandSet: 0x04, command: 0x57, length: 8, offset: 4, rest: 0x01, mask: 0x10)

    var commandSet: UInt8
    var command: UInt8
    var length: Int
    var offset: Int
    var rest: UInt8
    /// 押している間だけ変わるビット
    var mask: UInt8

    /// 対象のメッセージでなければ nil
    func isPressed(_ f: DUMLFrame) -> Bool? {
        guard f.commandSet == commandSet, f.command == command, f.payload.count == length else { return nil }
        return (f.payload[offset] ^ rest) & mask == mask
    }
}

/// 「触らない→何度か押す」の記録から、押すたびに変わって戻るビットを探す。
struct ButtonLearner {
    private struct Key: Hashable { var set: UInt8; var command: UInt8; var length: Int }
    private var idle: [Key: [[UInt8]]] = [:]
    private var pressed: [Key: [[UInt8]]] = [:]

    mutating func add(_ f: DUMLFrame, pressing: Bool) {
        guard f.flags & 0x80 == 0 else { return }
        let key = Key(set: f.commandSet, command: f.command, length: f.payload.count)
        if pressing { pressed[key, default: []].append(f.payload) } else { idle[key, default: []].append(f.payload) }
    }

    func result() -> ButtonMapping? {
        var best: (mapping: ButtonMapping, score: Int)?
        for (key, list) in pressed {
            if (key.set == 0x04 && key.command == 0x05) || (key.set == 0x05 && key.command == 0x06) { continue }
            let quiet = idle[key] ?? []
            if !quiet.isEmpty && quiet.count < 10 { continue }
            let first = key.set == 0x04 && key.command == 0x57 && key.length >= 7 ? 4 : 0
            for i in stride(from: first, to: key.length, by: 1) {
                let restValues = Set(quiet.map { $0[i] })
                guard restValues.count <= 1 else { continue }
                let rest = restValues.first ?? 0
                for bit in 0..<8 {
                    let mask = UInt8(1) << UInt8(bit)
                    var presses = 0
                    var held = 0
                    var before = false
                    for p in list {
                        let on = (p[i] ^ rest) & mask != 0
                        if on { held += 1 }
                        if on && !before { presses += 1 }
                        before = on
                    }
                    // 1回だけの変化は偶然と区別できない
                    guard presses >= 2 else { continue }
                    let score = presses * 1000 + min(held, 999)
                    if score > (best?.score ?? 0) {
                        best = (ButtonMapping(commandSet: key.set, command: key.command, length: key.length,
                                              offset: i, rest: rest, mask: mask), score)
                    }
                }
            }
        }
        return best?.mapping
    }
}

enum Rotation {
    /// 順番に並んだ候補から、今の次を返す。今が候補にないときは先頭。
    static func next(after current: String, in list: [String]) -> String? {
        guard let i = list.firstIndex(of: current) else { return list.first }
        return list.count > 1 ? list[(i + 1) % list.count] : nil
    }
}

/// 受信ログ。同じ内容の繰り返しは省き、変化したときだけ残す。
struct ChangeLog {
    private struct Key: Hashable { var sender: UInt8; var set: UInt8; var command: UInt8; var length: Int }
    private var last: [Key: [UInt8]] = [:]
    private(set) var lines: [String] = []

    mutating func note(_ text: String, time: Double) {
        if lines.count >= 1500 { lines.removeFirst(300) }
        lines.append(String(format: "%7.2f ", time) + text)
    }

    mutating func add(_ f: DUMLFrame, phase: String, time: Double) {
        // 姿勢・電池・モーターの負荷は常に変わるので残さない
        if (f.commandSet == 0x04 && f.command == 0x6F) || (f.commandSet == 0x04 && f.command == 0x05) || (f.commandSet == 0x05 && f.command == 0x06) { return }
        let key = Key(sender: f.sender, set: f.commandSet, command: f.command, length: f.payload.count)
        guard last[key] != f.payload else { return }
        last[key] = f.payload
        note(phase + String(format: " %02x %02x/%02x ", f.sender, f.commandSet, f.command)
             + f.payload.map { String(format: "%02x", $0) }.joined(separator: " "), time: time)
    }
}

// MARK: - 追尾の制御

/// 1軸ぶんの首振り制御。映像と通信の遅れを見込み、相手の動く速さを推定して先回りする。
struct AxisController {
    private let maxSpeed: Double           // 度/秒
    private let acceleration = 200.0       // 度/秒^2
    private let reaction: Double           // 命令してから首が動くまで（秒）
    private var delay: Double              // 命令してから映像に表れるまで（秒）。映像の遅れを含む
    private let ratio: Double              // 命令した速さに対する、実際の速さ
    private let measured: Bool
    private var angle = 0.0                // 命令の積み上げから求めた首の向き
    private var history: [(time: Double, angle: Double)] = []
    private var subject: Double?
    private var velocity = 0.0
    private var command = 0.0
    /// 揺れが続いたときに下げる効き具合
    private(set) var care = 1.0
    private var side = 0
    private var turns: [Double] = []

    /// response は測った反応。まだなら控えめな見込みを使う。
    init(maxSpeed: Double = 90, response: Response? = nil) {
        self.maxSpeed = maxSpeed
        reaction = min(max(response?.total ?? 0.2, 0.05), 1.5)
        delay = reaction + 0.08
        ratio = min(max(response?.ratio ?? 1, 0.3), 2.5)
        measured = response != nil
    }

    /// error は画面中央からのずれ（度）、captured はその映像が撮られた時刻。次に出す速度（度/秒）を返す。
    mutating func update(error: Double, time: Double, captured: Double) -> Double {
        if !measured { watch(error, time) }
        let dt = advance(time)
        // 今見えている映像は少し前のものなので、そのときの首の向きと合わせる
        let latency = min(max(time - captured, 0), 2.5)
        delay += (max(latency + reaction, 0.12) - delay) * min(dt / 0.3, 1)
        let seen = heading(at: captured - reaction) + error
        let pace = min(dt / 0.04, 1.5), quick = min(0.37 / delay, 1.3)
        let predicted = (subject ?? seen) + velocity * dt
        let miss = seen - predicted
        subject = predicted + min(0.67 * pace * quick, 0.9) * miss
        let push = 0.174 * pace * pace * quick * quick
        velocity = min(max(velocity + push * miss / dt, -maxSpeed), maxSpeed)
        return steer(dt)
    }

    /// 見えない間も、最後に見た位置と速さから居場所を見込んで動かす
    mutating func coast(time: Double) -> Double {
        let dt = advance(time)
        guard let s = subject else { return 0 }
        velocity *= pow(0.25, dt)
        subject = s + velocity * dt
        return steer(dt)
    }

    private mutating func advance(_ time: Double) -> Double {
        let dt = min(max(time - (history.last?.time ?? time - 0.04), 0.005), 0.2)
        angle += command * dt
        history.append((time, angle))
        while history.count > 2, history[1].time < time - 4 { history.removeFirst() }
        return dt
    }

    /// その時刻に首がどこを向いていたか
    private func heading(at time: Double) -> Double {
        guard let first = history.first, let last = history.last, time > first.time else { return history.first?.angle ?? 0 }
        guard time < last.time, let i = history.lastIndex(where: { $0.time <= time }), i + 1 < history.count else { return last.angle }
        let a = history[i], b = history[i + 1]
        return a.angle + (b.angle - a.angle) * (time - a.time) / max(b.time - a.time, 1e-6)
    }

    private mutating func steer(_ dt: Double) -> Double {
        let ahead = (subject ?? angle) + velocity * delay * care - angle
        let gain = measured ? min(0.35 / delay, 1.6) : min(0.23 / delay, 1.1) * care
        let want = min(max(velocity * care + gain * ahead, -maxSpeed), maxSpeed)
        let limit = acceleration * dt
        command += min(max(want - command, -limit), limit)
        return abs(command) > 0.6 ? command / ratio : 0
    }

    /// 中央をまたいで左右に大きく振れるのをくり返したら、効きを弱める。
    private mutating func watch(_ error: Double, _ time: Double) {
        let now = error > 4 ? 1 : error < -4 ? -1 : 0
        guard now != 0, now != side else { return }
        if side != 0 { turns = turns.filter { time - $0 < 7 } + [time] }
        side = now
        if turns.count >= 3 {
            care = max(0.5, care * 0.7)
            turns = []
        }
    }
}

/// 命令した首振りに、首がいつ・どれだけ応えるか
struct Response: Codable, Equatable {
    var delay: Double    // 動き始めるまで（秒）
    var lag: Double      // 速さが乗るまで（秒）
    var ratio: Double    // 命令した速さに対する、実際の速さ。負なら向きが逆。
    var total: Double { delay + lag }

    struct Sample { var time: Double; var command: Double; var angle: Double }

    /// 止まった物を見ながら首を振った記録から求める。angle は首の向き（度）。
    static func fit(_ samples: [Sample]) -> Response? {
        guard let start = samples.first?.time, let end = samples.last?.time, samples.count > 40, end - start > 4 else { return nil }
        let dt = 0.02
        let count = Int((end - start) / dt) + 1
        var commands = [Double](repeating: 0, count: count)
        var i = 0
        for k in 0..<count {
            let t = start + Double(k) * dt
            while i + 1 < samples.count, samples[i + 1].time <= t { i += 1 }
            commands[k] = samples[i].command
        }
        let n = Double(samples.count)
        let meanY = samples.reduce(0) { $0 + $1.angle } / n
        var best: (error: Double, value: Response)?
        for lag in [0.02, 0.08, 0.15, 0.25, 0.4, 0.6, 0.9, 1.3] {
            // 遅れなしの動きを1回だけ計算し、遅れは時間をずらして調べる
            var path = [Double](repeating: 0, count: count)
            var speed = 0.0, sum = 0.0
            for k in 0..<count {
                speed += (commands[k] - speed) * min(dt / lag, 1)
                sum += speed * dt
                path[k] = sum
            }
            for step in 0...80 {
                let delay = Double(step) * 0.02
                var sx = 0.0, sxx = 0.0, sxy = 0.0, syy = 0.0
                for s in samples {
                    let k = Int((s.time - start - delay) / dt)
                    let x = k < 0 ? 0 : path[min(k, count - 1)]
                    let y = s.angle - meanY
                    sx += x; sxx += x * x; sxy += x * y; syy += y * y
                }
                let spread = sxx - sx * sx / n
                guard spread > 1 else { continue }
                let slope = sxy / spread
                let error = (max(syy - slope * sxy, 0) / n).squareRoot()
                if error < (best?.error ?? .infinity) { best = (error, Response(delay: delay, lag: lag, ratio: slope)) }
            }
        }
        guard let best, abs(best.value.ratio) > 0.2, abs(best.value.ratio) < 4, best.error < 1.5 else { return nil }
        return best.value
    }
}

/// 7Pが1秒ごとに送ってくる、カメラの向き（度）
func gimbalHeading(_ p: [UInt8]) -> (yaw: Double, pitch: Double)? {
    guard p.count >= 40 else { return nil }
    func number(_ at: Int) -> Double {
        let bits = UInt32(p[at]) | UInt32(p[at + 1]) << 8 | UInt32(p[at + 2]) << 16 | UInt32(p[at + 3]) << 24
        return Double(Float(bitPattern: bits))
    }
    let w = number(24), x = number(28), y = number(32), z = number(36)
    let size = w * w + x * x + y * y + z * z
    guard size.isFinite, abs(size - 1) < 0.05 else { return nil }
    let yaw = atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z))
    let pitch = asin(min(max(2 * (w * y - z * x), -1), 1))
    return (yaw * 180 / .pi, pitch * 180 / .pi)
}

enum FieldOfView {
    /// 焦点距離（35mm換算）と倍率から、16:9映像の長辺と短辺の画角（度）を求める
    static func degrees(millimeters: Double) -> (long: Double, short: Double) {
        let half = 18 / max(millimeters, 1)
        return (2 * atan(half) * 180 / .pi, 2 * atan(half * 9 / 16) * 180 / .pi)
    }
}

/// 向きの設定が逆だと、動かすほど被写体から離れる。正しいと確認できるまでの間だけ見張る。
struct DirectionGuard {
    private var best = 1.0
    private var since: Double?
    private var farthest = 0.0

    enum Verdict { case watching, correct, wrong }

    mutating func reset() { self = DirectionGuard() }

    mutating func check(error: Double, moving: Bool, time: Double) -> Verdict {
        farthest = max(farthest, error)
        if farthest > 0.12, error < 0.06 { return .correct }
        guard moving else { since = nil; best = error; return .watching }
        if error < best { best = error; since = time }
        guard let since else { self.since = time; return .watching }
        return error > 0.35 && error > best + 0.2 && time - since > 2 ? .wrong : .watching
    }
}

// MARK: - 見た目による追尾

/// 追尾用に縮めた映像。明るさと色を同じ大きさで持つ。
struct TrackImage {
    var width: Int
    var height: Int
    var luma: [UInt8] = []
    var cb: [UInt8] = []
    var cr: [UInt8] = []
}

/// 覚えた模様と色に一番近い場所と大きさを、次のコマで探す。人以外の物も追える。
struct TemplateTracker {
    private static let grid = 10   // 中心から片側の標本数
    private struct Look { var luma: [Float] = []; var cb: [Float] = []; var cr: [Float] = [] }

    private(set) var x: Double
    private(set) var y: Double
    private(set) var scale = 1.0
    private var halfWidth: Double
    private var halfHeight: Double
    private var vx = 0.0
    private var vy = 0.0
    private var original: Look     // 追い始めの見た目
    private var recent: Look       // 少しずつ更新する見た目
    private(set) var misses = 0
    /// 追い始めの見た目との近さ。低いときは背景へ流れた疑いがある。
    private(set) var fidelity: Float = 1

    /// 座標と大きさは左上原点の 0...1
    init?(image: TrackImage, centerX: Double, centerY: Double, width: Double, height: Double) {
        guard image.width > 40, image.height > 40, image.luma.count == image.width * image.height else { return nil }
        x = centerX * Double(image.width)
        y = centerY * Double(image.height)
        halfWidth = max(6, width * Double(image.width) / 2)
        halfHeight = max(6, height * Double(image.height) / 2)
        original = Look()
        recent = Look()
        original = look(image, x, y, 1)
        recent = original
    }

    /// 今の範囲（0...1、左上原点）
    func box(in image: TrackImage) -> (x: Double, y: Double, width: Double, height: Double) {
        let w = Double(image.width), h = Double(image.height)
        return ((x - halfWidth * scale) / w, (y - halfHeight * scale) / h, halfWidth * scale * 2 / w, halfHeight * scale * 2 / h)
    }

    private func look(_ image: TrackImage, _ cx: Double, _ cy: Double, _ s: Double) -> Look {
        var out = Look()
        let g = Self.grid
        for j in -g...g {
            let py = min(max(Int(cy + Double(j) * halfHeight * s / Double(g)), 0), image.height - 1)
            for i in -g...g {
                let px = min(max(Int(cx + Double(i) * halfWidth * s / Double(g)), 0), image.width - 1)
                let k = py * image.width + px
                out.luma.append(Float(image.luma[k]))
                out.cb.append(Float(image.cb[k]))
                out.cr.append(Float(image.cr[k]))
            }
        }
        return out
    }

    /// 模様の一致（明るさの違いは無視）と色の近さを合わせた点数。1に近いほど似ている。
    private func score(_ ref: Look, _ image: TrackImage, _ cx: Double, _ cy: Double, _ s: Double) -> Float {
        let g = Self.grid
        let n = Float(ref.luma.count)
        var sa: Float = 0, sb: Float = 0, saa: Float = 0, sbb: Float = 0, sab: Float = 0, diff: Float = 0
        var k = 0
        for j in -g...g {
            let py = min(max(Int(cy + Double(j) * halfHeight * s / Double(g)), 0), image.height - 1)
            let row = py * image.width
            for i in -g...g {
                let p = row + min(max(Int(cx + Double(i) * halfWidth * s / Double(g)), 0), image.width - 1)
                let a = ref.luma[k], b = Float(image.luma[p])
                sa += a; sb += b; saa += a * a; sbb += b * b; sab += a * b
                diff += abs(ref.cb[k] - Float(image.cb[p])) + abs(ref.cr[k] - Float(image.cr[p]))
                k += 1
            }
        }
        let va = saa - sa * sa / n, vb = sbb - sb * sb / n
        let pattern = va > n && vb > n ? (sab - sa * sb / n) / (va * vb).squareRoot() : 0
        let color = max(0, 1 - diff / n / 2 / 20)
        return 0.6 * pattern + 0.4 * color
    }

    /// 見つかれば点数を返し、位置と大きさを更新する。
    mutating func update(_ image: TrackImage) -> Float? {
        let small = min(halfWidth, halfHeight) * scale
        let reach = max(12, max(halfWidth, halfHeight) * scale) * min(1 + Double(misses) * 0.4, 5)
        let step = max(2, small / 5)
        let usesOriginal = misses > 0
        func rate(_ cx: Double, _ cy: Double, _ s: Double) -> Float {
            let now = score(recent, image, cx, cy, s)
            return usesOriginal ? max(now, score(original, image, cx, cy, s)) : now
        }
        // 半分以上が画面の外にある場所は選ばない。端の何もない所を追い続けてしまうため。
        func visible(_ cx: Double, _ cy: Double, _ s: Double) -> Bool {
            let w = halfWidth * s, h = halfHeight * s
            let inX = min(cx + w, Double(image.width)) - max(cx - w, 0), inY = min(cy + h, Double(image.height)) - max(cy - h, 0)
            return inX > 0 && inY > 0 && inX * inY > w * h * 4 * 0.5
        }
        var best: (score: Float, x: Double, y: Double, scale: Double) = (-1, x, y, scale)
        func search(_ cx: Double, _ cy: Double, _ r: Double, _ step: Double, _ s: Double) {
            for ny in stride(from: cy - r, through: cy + r, by: step) where ny >= 0 && ny < Double(image.height) {
                for nx in stride(from: cx - r, through: cx + r, by: step) where nx >= 0 && nx < Double(image.width) && visible(nx, ny, s) {
                    let v = rate(nx, ny, s)
                    if v > best.score { best = (v, nx, ny, s) }
                }
            }
        }
        search(x + vx, y + vy, reach, step, scale)
        search(best.x, best.y, step, 1, scale)
        for s in [scale * 0.94, scale * 1.06] where s > 0.3 && s < 3.5 { search(best.x, best.y, 1, 1, s) }

        guard best.score > 0.62 else {
            misses += 1
            vx *= 0.8
            vy *= 0.8
            return nil
        }
        vx = misses == 0 ? vx * 0.4 + (best.x - x) * 0.6 : 0
        vy = misses == 0 ? vy * 0.4 + (best.y - y) * 0.6 : 0
        misses = 0
        x = best.x
        y = best.y
        scale = best.scale
        // 最初の見た目から離れすぎない範囲で、今の見た目に合わせる
        fidelity = score(original, image, x, y, scale)
        if best.score > 0.75, fidelity > 0.45 {
            let now = look(image, x, y, scale)
            for i in recent.luma.indices {
                recent.luma[i] += (now.luma[i] - recent.luma[i]) * 0.08
                recent.cb[i] += (now.cb[i] - recent.cb[i]) * 0.08
                recent.cr[i] += (now.cr[i] - recent.cr[i]) * 0.08
            }
        }
        return best.score
    }

    /// 画角が m 倍に狭まったとき、中央を基準に位置と大きさを合わせる
    mutating func magnify(_ m: Double, width: Int, height: Int) {
        x = Double(width) / 2 + (x - Double(width) / 2) * m
        y = Double(height) / 2 + (y - Double(height) / 2) * m
        halfWidth *= m
        halfHeight *= m
        vx *= m
        vy *= m
    }

    /// レンズを替えた直後に、覚えた見た目と一番近い場所（0...1）を見込みの位置のまわりから探す。
    /// 似ているだけの別の場所へ動かないよう、厳しめに判定する。
    /// aligned は映像全体で位置を合わせた後かどうか。その場合は、相手の奥行きによる小さなずれだけを直す。
    func locate(_ image: TrackImage, aligned: Bool) -> (x: Double, y: Double, score: Float)? {
        let small = min(halfWidth, halfHeight) * scale
        let reach = max(halfWidth, halfHeight) * scale * (aligned ? 0.5 : 1) + 4
        var best: (score: Float, x: Double, y: Double) = (-1, x, y)
        func search(_ cx: Double, _ cy: Double, _ r: Double, _ step: Double) {
            for s in [scale * 0.85, scale, scale * 1.18] {
                for ny in stride(from: cy - r, through: cy + r, by: step) where ny >= 0 && ny < Double(image.height) {
                    for nx in stride(from: cx - r, through: cx + r, by: step) where nx >= 0 && nx < Double(image.width) {
                        let v = max(score(recent, image, nx, ny, s), score(original, image, nx, ny, s))
                        if v > best.score { best = (v, nx, ny) }
                    }
                }
            }
        }
        let step = max(2, small / 4)
        search(x, y, reach, step)
        search(best.x, best.y, step, 1)
        guard best.score > 0.72 else { return nil }
        return (best.x / Double(image.width), best.y / Double(image.height), best.score)
    }

    /// 別の方法で見つかった位置に合わせ直す（0...1）
    mutating func move(toX nx: Double, y ny: Double, in image: TrackImage) {
        x = nx * Double(image.width)
        y = ny * Double(image.height)
        vx = 0
        vy = 0
    }
}

/// 検出した人の中から、追っている本人を選ぶ。座標は左上原点の 0...1。
struct PersonPicker {
    struct Box: Equatable {
        var x: Double, y: Double, width: Double, height: Double   // x, y は中心
    }

    private(set) var last: Box
    private var vx = 0.0
    private var vy = 0.0
    private var look: [Float]
    private var lastTime: Double
    /// レンズを替えた直後は色味が変わるので、次に見つけたときに覚え直す
    private var relearn = false

    init(_ box: Box, look: [Float], time: Double) {
        last = box
        self.look = look
        lastTime = time
    }

    /// 服などの明るさと色の分布。人の範囲の中央寄りだけを見る。
    static func look(_ image: TrackImage, _ b: Box) -> [Float] {
        var out = [Float](repeating: 0, count: 72)
        let w = Double(image.width), h = Double(image.height)
        let x0 = max(0, Int((b.x - b.width * 0.3) * w)), x1 = min(image.width - 1, Int((b.x + b.width * 0.3) * w))
        let y0 = max(0, Int((b.y - b.height * 0.35) * h)), y1 = min(image.height - 1, Int((b.y + b.height * 0.45) * h))
        guard x1 >= x0, y1 >= y0 else { return out }
        for y in y0...y1 {
            for x in x0...x1 {
                let k = y * image.width + x
                // 色は中間付近に集まるので、その範囲を細かく分ける
                let cb = min(max((Int(image.cb[k]) - 80) / 12, 0), 7), cr = min(max((Int(image.cr[k]) - 80) / 12, 0), 7)
                out[cb * 8 + cr] += 1
                out[64 + Int(image.luma[k]) / 32] += 1
            }
        }
        let n = Float((x1 - x0 + 1) * (y1 - y0 + 1))
        return out.map { $0 / n }
    }

    /// 0...1。1に近いほど似ている。
    static func likeness(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == 72, b.count == 72 else { return 0 }
        var color: Float = 0, light: Float = 0
        for i in 0..<64 { color += (a[i] * b[i]).squareRoot() }
        for i in 64..<72 { light += (a[i] * b[i]).squareRoot() }
        return Double(color * 0.65 + light * 0.35)
    }

    /// 本人とみた番号を返し、位置と見た目を更新する。いなければ nil。
    mutating func pick(_ boxes: [Box], looks: [[Float]], time: Double) -> Int? {
        let missing = max(0, time - lastTime)
        let reach = min(missing, 0.5)
        let px = last.x + vx * reach, py = last.y + vy * reach
        let allowance = 0.9 + missing * 2.5
        var best: (index: Int, score: Double)?
        for (i, b) in boxes.enumerated() {
            let gap = hypot((b.x - px) / (last.width + 0.04), (b.y - py) / (last.height + 0.04))
            let size = abs(log(max(b.height, 0.01) / max(last.height, 0.01)))
            let like = relearn ? 0.7 : Self.likeness(look, looks[i])
            let near = gap < allowance && size < 0.7 + missing
            // 離れた場所でも、見た目がよく似ていれば本人とみる
            guard near ? like > 0.3 : missing > 0.4 && like > 0.8 else { continue }
            let score = like - 0.5 * min(gap / allowance, 1.5) - 0.2 * min(size, 1)
            if score > (best?.score ?? -9) { best = (i, score) }
        }
        guard let best else { return nil }
        let b = boxes[best.index]
        let dt = max(missing, 0.005)
        if missing < 0.3, !relearn {
            let k = min(dt / 0.15, 1)
            vx += ((b.x - last.x) / dt - vx) * k
            vy += ((b.y - last.y) / dt - vy) * k
        } else {
            vx = 0
            vy = 0
        }
        // ほかの人と重なっている間は、見た目を覚え直さない
        let crowded = boxes.enumerated().contains { i, o in
            i != best.index && abs(o.x - b.x) < (o.width + b.width) / 2 && abs(o.y - b.y) < (o.height + b.height) / 2
        }
        if relearn { look = looks[best.index] } else if !crowded {
            for i in look.indices { look[i] += (looks[best.index][i] - look[i]) * 0.05 }
        }
        relearn = false
        last = b
        lastTime = time
        return best.index
    }

    /// 人の検出が途切れている間、ほかの方法で分かった位置に合わせる
    mutating func follow(_ b: Box) { last.x = b.x; last.y = b.y }

    mutating func magnify(_ m: Double) {
        last = Box(x: 0.5 + (last.x - 0.5) * m, y: 0.5 + (last.y - 0.5) * m, width: last.width * m, height: last.height * m)
        // 画面の外に出たぶんは、端から入ってくるものとして待つ
        last.x = min(max(last.x, 0), 1)
        last.y = min(max(last.y, 0), 1)
        vx = 0
        vy = 0
        if abs(log(m)) > 0.1 { relearn = true }
    }
}

// MARK: - 録画ボタン

/// 1回押すと写真、2回で録画開始。録画はこのボタンでは止まらず、録画中は何回押しても写真になる。
struct RecordButton {
    enum Press { case gimbalOnce, gimbalTwice, phone }
    /// wait は、2回目が来なければ写真を撮る
    enum Action { case none, startRecording, photo, wait }

    private var lastGimbal = -10.0
    private var lastPhone = -10.0
    private var started = -10.0
    private var waiting = false
    static let window = 0.45

    mutating func press(_ kind: Press, recording: Bool, time: Double) -> Action {
        switch kind {
        case .gimbalOnce, .gimbalTwice:
            lastGimbal = time
            // 同じ操作が音量ボタンとして先に届いていたら、そちらは取り消す
            waiting = false
            if time - started < 0.7 { return .none }
            if recording || kind == .gimbalOnce { return .photo }
        case .phone:
            if time - lastGimbal < 0.7 || time - started < 0.7 { return .none }
            if recording { return .photo }
            let gap = time - lastPhone
            lastPhone = time
            guard waiting, gap < Self.window else { waiting = true; return .wait }
            waiting = false
        }
        started = time
        return .startRecording
    }

    /// 2回目が来なかったので写真を撮るべきなら true
    mutating func settle(time: Double) -> Bool {
        guard waiting, time - lastPhone >= Self.window - 0.05 else { return false }
        waiting = false
        return true
    }
}

// MARK: - 首の限界

/// 動ける限界に当たった首へ命令を送り続けないための見張り。
struct StallGuard {
    private var pushed = 0.0             // 前の報告から、命令で動いたはずの角度
    private var last: Double?
    private(set) var blocked = 0.0       // 動けない向き。1か-1、なければ0
    private var since = 0.0

    mutating func push(_ speed: Double, seconds: Double) { pushed += speed * seconds }

    /// 7Pが知らせてきた実際の向き（度）。動けなくなったと分かったときだけ true。
    mutating func report(_ angle: Double, time: Double) -> Bool {
        defer { last = angle; pushed = 0 }
        guard let last, abs(pushed) > 8 else { return false }
        let moved = (angle - last + 540).truncatingRemainder(dividingBy: 360) - 180
        guard abs(moved) < 1 else { return false }
        blocked = pushed > 0 ? 1 : -1
        since = time
        return true
    }

    /// 動けない向きへの命令なら true。逆向きの命令が来るか、少し経てば解く。
    mutating func stops(_ speed: Double, time: Double) -> Bool {
        guard blocked != 0 else { return false }
        if speed * blocked < 0 || time - since > 4 { blocked = 0; return false }
        return true
    }
}

// MARK: - 解析の拡大

/// 広角で相手が小さいとき、画面の中央を何倍に拡大して解析するか。
enum AnalysisZoom {
    /// width などは画面全体に対する割合。dx, dy は中央からのずれ。
    static func choose(width: Double, height: Double, dx: Double, dy: Double, limit: Double) -> Double {
        let fit = 0.16 / max(min(width, height), 0.001)
        // 相手が拡大した範囲の外へ出ないようにする
        let inside = 0.3 / max(abs(dx), abs(dy), 0.001)
        return min(max(min(fit, inside), 1), max(limit, 1))
    }
}

// MARK: - レンズどうしの位置合わせ

/// 望遠の映像全体が、広角の映像のどこに写っているかを探す。
/// 背景も手がかりになるので、追っている範囲だけで探すより確実に合う。
enum LensAlign {
    struct Hit: Equatable { var dx: Double; var dy: Double; var score: Double }

    private struct Patch {
        var width: Int, height: Int
        var values: [Float]
    }

    /// 明るさを平均しながら縮める
    private static func shrink(_ image: TrackImage, _ width: Int, _ height: Int) -> Patch {
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let y0 = y * image.height / height, y1 = max(y0 + 1, (y + 1) * image.height / height)
            for x in 0..<width {
                let x0 = x * image.width / width, x1 = max(x0 + 1, (x + 1) * image.width / width)
                var sum = 0
                for v in y0..<y1 { for u in x0..<x1 { sum += Int(image.luma[v * image.width + u]) } }
                out[y * width + x] = Float(sum) / Float((y1 - y0) * (x1 - x0))
            }
        }
        return Patch(width: width, height: height, values: out)
    }

    private static func likeness(_ patch: [Float], _ power: Float, _ w: Int, _ h: Int, _ wide: Patch, _ x0: Int, _ y0: Int) -> Double {
        var sum: Float = 0, square: Float = 0, cross: Float = 0
        for y in 0..<h {
            let row = (y0 + y) * wide.width + x0, line = y * w
            for x in 0..<w {
                let b = wide.values[row + x]
                sum += b
                square += b * b
                cross += patch[line + x] * b
            }
        }
        let spread = square - sum * sum / Float(w * h)
        guard spread > 1, power > 1 else { return -1 }
        return Double(cross / (spread * power).squareRoot())
    }

    /// ratio は広角に対する望遠の画角の割合（1未満）。dx, dy は広角の画面での、望遠の中心の位置ずれ（0...1）。
    static func find(tele: TrackImage, in wide: TrackImage, ratio: Double, reach: Double) -> Hit? {
        guard ratio < 0.95, ratio > 0.05, tele.width > 20, wide.width > 20,
              tele.luma.count == tele.width * tele.height, wide.luma.count == wide.width * wide.height else { return nil }
        let long = Double(max(wide.width, wide.height))
        var best = Hit(dx: 0, dy: 0, score: -2)
        var bestScale = 1.0
        // 粗く全体を探してから、細かく合わせる
        for (level, size) in [40.0, 96.0].enumerated() {
            var found = Hit(dx: 0, dy: 0, score: -2), foundScale = 1.0
            for s in level == 0 ? [0.94, 1, 1.06] : [bestScale] {
                let k = ratio * s, q = min(1, size / (long * k))
                let small = shrink(wide, max(8, Int((Double(wide.width) * q).rounded())), max(8, Int((Double(wide.height) * q).rounded())))
                let w = min(small.width, max(6, Int((Double(small.width) * k).rounded())))
                let h = min(small.height, max(6, Int((Double(small.height) * k).rounded())))
                var patch = shrink(tele, w, h).values
                let mean = patch.reduce(0, +) / Float(patch.count)
                for i in patch.indices { patch[i] -= mean }
                let power = patch.reduce(0) { $0 + $1 * $1 }
                // reach は短辺に対する割合。上下左右とも同じ角度だけ探す
                let radius = reach * Double(min(small.width, small.height))
                let cx = Int((best.dx * Double(small.width)).rounded()), cy = Int((best.dy * Double(small.height)).rounded())
                let r = level == 0 ? Int(radius) + 1 : 3
                let left = (small.width - w) / 2, top = (small.height - h) / 2
                for dy in (cy - r)...(cy + r) {
                    let y0 = top + dy
                    guard y0 >= 0, y0 + h <= small.height else { continue }
                    for dx in (cx - r)...(cx + r) {
                        let x0 = left + dx
                        guard x0 >= 0, x0 + w <= small.width else { continue }
                        let v = likeness(patch, power, w, h, small, x0, y0)
                        if v > found.score {
                            found = Hit(dx: Double(dx) / Double(small.width), dy: Double(dy) / Double(small.height), score: v)
                            foundScale = s
                        }
                    }
                }
            }
            best = found
            bestScale = foundScale
        }
        return best.score > -2 ? best : nil
    }
}
