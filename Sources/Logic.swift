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
    var record: Bool
    var trigger: Bool
    /// 引き金の2度押しや長押し。ジンバル自身が処理する。
    var triggerGesture: Bool
    var zoom: Zoom?

    init?(_ f: DUMLFrame) {
        guard Self.matches(f) else { return nil }
        let b4 = f.payload[4], b5 = f.payload[5], b6 = f.payload[6]
        record = b6 & 0x08 != 0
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

    /// +1=望遠側、-1=広角側、nil=ホイール以外
    func direction(of f: DUMLFrame) -> Int? {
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
            let idle = samples[.idle]?[key] ?? []
            // 姿勢や電池など、ゆっくり届く状態通知は安静時の変化を見分けられないので除く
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
                let us = u.map { Int8(bitPattern: $0 &- rest) > 0 }, ds = d.map { Int8(bitPattern: $0 &- rest) > 0 }
                var score = min(u.count, d.count) * 2
                if Set(us).count == 1, Set(ds).count == 1, us[0] != ds[0] {
                    m.teleIsPositive = us[0]
                    score += 1
                } else if Set(u).isDisjoint(with: d), Set(u).count <= 4, Set(d).count <= 4 {
                    m.teleValues = Set(u).sorted()
                    m.wideValues = Set(d).sorted()
                } else { continue }
                if score > (best?.score ?? 0) { best = (m, score) }
            }
        }
        return best?.mapping
    }
}

// MARK: - 追尾の制御

enum TrackingControl {
    /// 画面中央からのずれ(-0.5...0.5、右と上が正)を首振り速度(度/秒)にする。ズームするほど遅くする。
    static func speed(offset: Double, zoom: Double, maxSpeed: Double = 40) -> Double {
        let dead = 0.04
        guard abs(offset) > dead else { return 0 }
        let v = (abs(offset) - dead) * 110 / max(1, zoom)
        return (offset < 0 ? -1 : 1) * min(v, maxSpeed)
    }
}

/// 向きの設定が逆だと被写体から離れ続ける。その状態を見つけて止めるための見張り。
struct RunawayGuard {
    private var best = 1.0
    private var since: Double?

    mutating func reset() { best = 1; since = nil }

    /// time は秒。離れ続けていたら true
    mutating func isRunningAway(error: Double, moving: Bool, time: Double) -> Bool {
        guard moving else { reset(); return false }
        if error < best { best = error; since = time }
        guard let since else { self.since = time; return false }
        return error > best + 0.12 && time - since > 0.6
    }
}
