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
        return best?.mapping
    }
}

// MARK: - ボタンの学習

struct ButtonMapping: Codable, Equatable {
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
        // 姿勢と電池は常に変わるので残さない
        if (f.commandSet == 0x04 && f.command == 0x05) || (f.commandSet == 0x05 && f.command == 0x06) { return }
        let key = Key(sender: f.sender, set: f.commandSet, command: f.command, length: f.payload.count)
        guard last[key] != f.payload else { return }
        last[key] = f.payload
        note(phase + String(format: " %02x %02x/%02x ", f.sender, f.commandSet, f.command)
             + f.payload.map { String(format: "%02x", $0) }.joined(separator: " "), time: time)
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
        return error > best + 0.2 && time - since > 1.0
    }
}

// MARK: - 見た目の模様による追尾

struct GrayImage {
    var width: Int
    var height: Int
    var pixels: [UInt8]
}

/// タップした周辺の模様を覚え、次のコマで一番似ている場所を探す。人以外の物も追える。
struct TemplateTracker {
    let halfWidth: Int
    let halfHeight: Int
    private(set) var x: Int
    private(set) var y: Int
    private var template: [Float] = []
    private var misses = 0

    /// 座標は左上原点の 0...1
    init?(image: GrayImage, centerX: Double, centerY: Double) {
        let side = max(image.width, image.height) / 16
        halfWidth = side
        halfHeight = side
        guard side >= 4, image.width > side * 4, image.height > side * 4 else { return nil }
        x = min(max(Int(centerX * Double(image.width)), side), image.width - side - 1)
        y = min(max(Int(centerY * Double(image.height)), side), image.height - side - 1)
        template = patch(image, x, y)
    }

    private func patch(_ image: GrayImage, _ cx: Int, _ cy: Int) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity((halfWidth + 1) * (halfHeight + 1))
        for dy in stride(from: -halfHeight, through: halfHeight, by: 2) {
            let row = (cy + dy) * image.width + cx
            for dx in stride(from: -halfWidth, through: halfWidth, by: 2) { out.append(Float(image.pixels[row + dx])) }
        }
        return out
    }

    /// 明るさの違いに影響されない似具合（-1...1）
    private func similarity(_ a: [Float], _ b: [Float]) -> Float {
        let n = Float(a.count)
        var sa: Float = 0, sb: Float = 0
        for i in a.indices { sa += a[i]; sb += b[i] }
        let ma = sa / n, mb = sb / n
        var ab: Float = 0, aa: Float = 0, bb: Float = 0
        for i in a.indices {
            let p = a[i] - ma, q = b[i] - mb
            ab += p * q; aa += p * p; bb += q * q
        }
        let d = (aa * bb).squareRoot()
        return d > n ? ab / d : 0   // 模様のない平らな場所は判定しない
    }

    /// 見つかれば似具合を返し、x と y を更新する。
    mutating func update(_ image: GrayImage) -> Float? {
        // 見失っている間は探す範囲を広げる
        let radius = halfWidth * (misses > 3 ? 3 : 1)
        var best: (score: Float, x: Int, y: Int) = (-1, x, y)
        func search(_ cx: Int, _ cy: Int, _ r: Int, _ step: Int) {
            for ny in stride(from: cy - r, through: cy + r, by: step) {
                for nx in stride(from: cx - r, through: cx + r, by: step) {
                    guard nx >= halfWidth, ny >= halfHeight, nx < image.width - halfWidth, ny < image.height - halfHeight else { continue }
                    let s = similarity(template, patch(image, nx, ny))
                    if s > best.score { best = (s, nx, ny) }
                }
            }
        }
        search(x, y, radius, 3)
        search(best.x, best.y, 2, 1)
        guard best.score > 0.5 else { misses += 1; return nil }
        misses = 0
        x = best.x
        y = best.y
        if best.score > 0.8 {
            // 見た目の変化に少しずつ合わせる
            let now = patch(image, x, y)
            for i in template.indices { template[i] += (now[i] - template[i]) * 0.05 }
        }
        return best.score
    }

    mutating func move(toX nx: Double, y ny: Double, in image: GrayImage) {
        x = min(max(Int(nx * Double(image.width)), halfWidth), image.width - halfWidth - 1)
        y = min(max(Int(ny * Double(image.height)), halfHeight), image.height - halfHeight - 1)
    }
}
