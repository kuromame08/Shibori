import Foundation

var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "ok   \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

// iPhone 18 Proで報告されている対応表: ISO固定にはシャッター固定が必要、3つ同時の固定は不可
let supported: [Set<ExposureParam>] = [[], [.aperture], [.shutter], [.aperture, .shutter], [.shutter, .iso]]
func solve(_ d: Set<ExposureParam>, _ p: ExposureParam, _ r: [ExposureParam]) -> Set<ExposureParam>? {
    ExposureSolver.resolve(desired: d, pinned: p, recency: r) { supported.contains($0) }
}
check(solve([.aperture], .aperture, [.aperture]) == [.aperture], "絞り優先")
check(solve([.aperture, .shutter], .shutter, [.shutter, .aperture]) == [.aperture, .shutter], "絞り+シャッター")
check(solve([.aperture, .shutter, .iso], .iso, [.iso, .shutter, .aperture]) == [.shutter, .iso], "3つ固定→絞りを解放")
check(solve([.iso], .iso, [.iso]) == [.shutter, .iso], "ISOだけ→シャッターも固定")
check(solve([.iso], .shutter, [.shutter, .iso]) == [], "シャッターをオート→全オート")

let f = Scale.apertures(min: 1.48, max: 4, stops: [1.48, 1.8, 2.8, 4])
check(f.first == 1.48 && f.last == 4 && f.contains(1.8) && f.contains(2.8) && f.count > 20, "F値の目盛り")
check(abs(Scale.seconds(angle: 180, fps: 24) - 1.0 / 48) < 1e-9, "シャッター角度")

check(DUML.crc8([0x55, 0x0d, 0x04]) == 0x33 && DUML.crc8([0x55, 0x0e, 0x04]) == 0x66, "CRC8")
let a = DUMLFrame(sender: 4, receiver: 2, sequence: 7, flags: 0, commandSet: 4, command: 5, payload: [1, 0x55, 3])
let bytes = DUML.encode(a)
var parser = DUMLParser()
var got = parser.feed([0x00, 0x55, 0x01] + bytes.prefix(6))
got += parser.feed(Array(bytes.dropFirst(6)) + bytes)
check(got == [a, a], "分割フレームの復元")
var broken = bytes
broken[12] ^= 1
check(parser.feed(broken).isEmpty, "壊れたフレームを捨てる")
check(Array(DUML.speed(yaw: -10, pitch: 5, sequence: 1)[11..<19]) == [0x9C, 0xFF, 0, 0, 50, 0, 0x80, 2], "速度命令")
// 公開されている正解フレームと1バイトずつ一致すること
check(DUML.speed(yaw: 30, pitch: 0, sequence: 1)
      == [0x55, 0x15, 0x04, 0xA9, 0x02, 0x04, 0x01, 0x00, 0x00, 0x04, 0x0C, 0x2C, 0x01, 0, 0, 0, 0, 0x80, 0x02, 0x23, 0xDE],
      "速度命令が参照フレームと一致")
check(DUML.speed(yaw: 0, pitch: 0, duration: 1, sequence: 2).suffix(4) == [0x80, 0x01, 0x08, 0xF0], "停止命令が参照フレームと一致")

func wheel(_ v: UInt8, _ n: UInt8) -> DUMLFrame {
    DUMLFrame(sender: 4, receiver: 2, sequence: 0, flags: 0, commandSet: 4, command: 0x57, payload: [n, 9, v])
}
var learner = WheelLearner()
for n in 0..<10 {
    learner.add(wheel(0, UInt8(n)), phase: .idle)
    learner.add(wheel(UInt8(n % 3), UInt8(n + 10)), phase: .tele)
    learner.add(wheel(255, UInt8(n + 20)), phase: .wide)
}
let m = learner.result()
check(m?.offset == 2 && m?.direction(of: wheel(2, 0)) == 1 && m?.direction(of: wheel(254, 0)) == -1
      && m?.direction(of: wheel(0, 0)) == nil, "ホイールの学習")

func handle(_ b4: UInt8, _ b5: UInt8 = 0, _ b6: UInt8 = 0) -> DUMLFrame {
    DUMLFrame(sender: 0x27, receiver: 2, sequence: 0, flags: 0x40, commandSet: 4, command: 0x57, payload: [0, 0, 0, 0, b4, b5, b6, 0])
}
check(HandleReport(handle(0x01))?.zoom == nil && HandleReport(handle(0x01, 0x03))?.zoom == .teleHold
      && HandleReport(handle(0x81, 0x03))?.zoom == .teleRelease && HandleReport(handle(0x81))?.zoom == .teleClick
      && HandleReport(handle(0x01, 0x18))?.zoom == .wideHold && HandleReport(handle(0x01, 0x1C))?.zoom == .wideRelease
      && HandleReport(handle(0x01, 0x04))?.zoom == .wideClick, "ズーム操作の読み取り")
check(HandleReport(handle(0x01, 0, 0x08))?.record == true && HandleReport(handle(0x11))?.trigger == true
      && HandleReport(handle(0x61))?.triggerGesture == true, "録画ボタンと引き金の読み取り")
var bits = WheelLearner()
for _ in 0..<12 { bits.add(handle(0x01), phase: .idle) }
for _ in 0..<5 { bits.add(handle(0x01, 0x03), phase: .tele); bits.add(handle(0x01, 0x18), phase: .wide) }
let bm = bits.result()
check(bm?.direction(of: handle(0x01, 0x03)) == 1 && bm?.direction(of: handle(0x01, 0x18)) == -1
      && bm?.direction(of: handle(0x01)) == nil, "決まった値で来るホイールの学習")

var mixed = WheelLearner()
for _ in 0..<12 { mixed.add(handle(0x01), phase: .idle) }
for n in 0..<20 {
    mixed.add(handle(0x01, n < 18 ? 0x03 : 0x04), phase: .tele)
    mixed.add(handle(0x01, n < 2 ? 0x03 : 0x18), phase: .wide)
}
let mm = mixed.result()
check(mm?.direction(of: handle(0x01, 0x03)) == 1 && mm?.direction(of: handle(0x01, 0x18)) == -1, "回しすぎが混ざったホイールの学習")

var push = ButtonLearner()
for _ in 0..<12 { push.add(handle(0x01), pressing: false) }
for _ in 0..<4 {
    for _ in 0..<3 { push.add(handle(0x01, 0, 0x10), pressing: true) }
    for _ in 0..<5 { push.add(handle(0x01), pressing: true) }
}
let pm = push.result()
check(pm?.offset == 6 && pm?.mask == 0x10 && pm?.isPressed(handle(0x01, 0, 0x10)) == true && pm?.isPressed(handle(0x01)) == false, "押し込みの学習")
check(Rotation.next(after: "24mm", in: ["13mm", "24mm", "100mm"]) == "100mm" && Rotation.next(after: "100mm", in: ["13mm", "24mm", "100mm"]) == "13mm"
      && Rotation.next(after: "48mm", in: ["13mm", "24mm"]) == "13mm" && Rotation.next(after: "24mm", in: ["24mm"]) == nil, "レンズの順送り")

var clicks = WheelLearner()
for _ in 0..<12 { clicks.add(handle(0x01), phase: .idle) }
for _ in 0..<5 {
    clicks.add(handle(0x81), phase: .tele); clicks.add(handle(0x01), phase: .tele)
    clicks.add(handle(0x01, 0x04), phase: .wide); clicks.add(handle(0x01), phase: .wide)
}
let cm = clicks.result()
check(cm?.direction(of: handle(0x81)) == 1 && cm?.direction(of: handle(0x01, 0x04)) == -1 && cm?.direction(of: handle(0x01)) == nil, "向きごとに別の場所へ届くホイールの学習")
check(ButtonMapping.trigger.isPressed(handle(0x11)) == true && ButtonMapping.trigger.isPressed(handle(0x01)) == false, "引き金の読み取り")

var changes = ChangeLog()
for _ in 0..<5 { changes.add(handle(0x01), phase: "none", time: 0) }
changes.add(handle(0x01, 0, 0x08), phase: "none", time: 1)
changes.add(handle(0x01), phase: "none", time: 2)
check(changes.lines.count == 3, "ログは変化だけを残す")

func scene(_ cx: Int, _ cy: Int, light: Int = 0, size: Double = 1, visible: Bool = true) -> TrackImage {
    var g = TrackImage(width: 320, height: 180)
    for y in 0..<180 {
        for x in 0..<320 {
            let dx = Int((Double(x - cx) / size).rounded()), dy = Int((Double(y - cy) / size).rounded())
            let inside = visible && abs(dx) < 10 && abs(dy) < 16
            let v = inside ? (((dx + 40) / 5) * 37 + ((dy + 40) / 5) * 91) % 160 + 50 : 90 + (x * 7 + y * 13) % 11
            g.luma.append(UInt8(min(255, v + light)))
            g.cb.append(inside ? 100 : 128)
            g.cr.append(inside ? 180 : 128)
        }
    }
    return g
}
func newCan() -> TemplateTracker? {
    TemplateTracker(image: scene(100, 90), centerX: 100.0 / 320, centerY: 0.5, width: 24.0 / 320, height: 36.0 / 180)
}
var can = newCan()
var followed = can != nil
for i in 1...20 where can?.update(scene(100 + i * 6, 90 - i, light: i)) == nil { followed = false }
check(followed && abs((can?.x ?? 0) - 220) <= 3 && abs((can?.y ?? 0) - 70) <= 3, "動く物を追える")
for _ in 0..<5 { _ = can?.update(scene(220, 70, visible: false)) }
check(can?.misses == 5, "隠れたら見失いと判定")
var back = false
for _ in 0..<6 where can?.update(scene(250, 80, light: 20)) != nil { back = true }
check(back && abs((can?.x ?? 0) - 250) <= 3, "離れた場所に出てきても見つけ直す")
var leaving = newCan()
var left = true
for i in 1...45 {
    let score = leaving?.update(scene(100 - i * 4, 90))
    if i > 30, score != nil { left = false }
}
check(left, "画面の外へ出たら、端を追い続けない")
var wideCan = newCan()
wideCan?.magnify(0.5, width: 320, height: 180)
let wideHit = wideCan?.locate(scene(136, 92, light: 4, size: 0.5), aligned: false)
check(wideHit != nil && abs((wideHit?.x ?? 0) * 320 - 136) <= 2 && abs((wideHit?.y ?? 0) * 180 - 92) <= 2, "レンズを替えてずれても位置を合わせる")
check(wideCan?.locate(scene(138, 94, size: 0.5, visible: false), aligned: false) == nil, "いなければ位置を合わせない")
/// 景色のどこを、どの広さで見ているかを決めて映像を作る
func landscape(_ cx: Double, _ cy: Double, _ width: Double, seed: Double = 0, gain: Double = 1) -> TrackImage {
    var g = TrackImage(width: 180, height: 320)
    for y in 0..<320 {
        for x in 0..<180 {
            let u = cx + (Double(x) + 0.5 - 90) / 180 * width, v = cy + (Double(y) + 0.5 - 160) / 180 * width
            var light = 40 * sin(u * 7.1 + seed) * cos(v * 5.3 + seed * 2) + 25 * sin(u * 17 + v * 13 + seed * 3)
            light += 20 * sin(u * 41 - v * 29 + seed) + (sin(u * 11 + seed) * sin(v * 9 - seed) > 0.4 ? 30 : 0)
            g.luma.append(UInt8(min(max(125 + light * gain, 0), 255)))
            g.cb.append(128)
            g.cr.append(128)
        }
    }
    return g
}
for ratio in [0.52, 0.26] {
    let wideView = landscape(0.5, 0.5, 1, gain: 0.8), teleView = landscape(0.58, 0.44, ratio)
    let hit = LensAlign.find(tele: teleView, in: wideView, ratio: ratio, reach: 0.25)
    let down = -0.06 * 180 / 320
    check((hit?.score ?? 0) > 0.8 && abs((hit?.dx ?? 9) - 0.08) < 0.015 && abs((hit?.dy ?? 9) - down) < 0.015, "レンズの位置の違いを合わせる（\(ratio)倍）")
}
var elsewhere = TrackImage(width: 180, height: 320)
for y in 0..<320 { for x in 0..<180 {
    elsewhere.luma.append(UInt8((x / 12 * 7919 + y / 12 * 104729) % 97 * 2 + 30))
    elsewhere.cb.append(128)
    elsewhere.cr.append(128)
} }
check((LensAlign.find(tele: elsewhere, in: landscape(0.5, 0.5, 1), ratio: 0.4, reach: 0.2)?.score ?? 0) < 0.75, "別の景色には合わせない")
let tiny = AnalysisZoom.choose(width: 0.04, height: 0.05, dx: 0.01, dy: 0.01, limit: 4)
check(abs(tiny - 4) < 1e-9 && AnalysisZoom.choose(width: 0.3, height: 0.3, dx: 0, dy: 0, limit: 4) == 1
      && abs(AnalysisZoom.choose(width: 0.04, height: 0.05, dx: 0.2, dy: 0, limit: 4) - 1.5) < 1e-9
      && AnalysisZoom.choose(width: 0.04, height: 0.05, dx: 0, dy: 0, limit: 2) == 2, "小さい相手だけを拡大して解析する")
var growing = newCan()
var grew = true
for i in 1...20 where growing?.update(scene(100, 90, size: 1 + Double(i) * 0.03)) == nil { grew = false }
check(grew && (growing?.scale ?? 0) > 1.3, "近づいて大きくなっても追える")

func simulate(_ subject: (Double) -> Double, delay: Double, gain: Double, frame: Double = 0.04,
              response: Response? = nil, hidden: (Double) -> Bool = { _ in false }) -> (peak: Double, late: Double) {
    var control = AxisController(response: response)
    let dt = 0.005, fov = 45.0
    var t = 0.0, angle = 0.0, speed = 0.0, nextFrame = 0.0
    var past: [(Double, Double)] = []
    var commands: [(Double, Double)] = []
    var peak = 0.0, late = 0.0
    while t < 8 {
        past.append((subject(t), angle))
        if t >= nextFrame {
            let p = past[max(0, past.count - 1 - Int(delay / 2 / dt))]
            commands.append((t + delay / 2, hidden(t) ? control.coast(time: t) : control.update(error: p.0 - p.1, time: t, captured: t - delay / 2)))
            nextFrame += frame
        }
        while commands.count > 1, commands[1].0 <= t { commands.removeFirst() }
        let goal = commands.first.map { $0.0 <= t ? $0.1 * gain : 0 } ?? 0
        speed += (goal - speed) * dt / 0.15
        angle += speed * dt
        let e = abs(subject(t) - angle) / fov
        peak = max(peak, e)
        if t > 5 { late = max(late, e) }
        t += dt
    }
    return (peak, late)
}
for (d, g) in [(0.2, 1.0), (0.3, 0.8), (0.3, 1.2), (0.45, 1.0)] {
    let walk = simulate({ max(0, $0 - 0.5) * 15 }, delay: d, gain: g)
    check(walk.peak < 0.35 && walk.late < 0.08, "歩く人を追い続ける（遅れ\(d)秒・速度\(g)倍）")
    let step = simulate({ $0 > 0.5 ? 12 : 0 }, delay: d, gain: g)
    check(step.peak < 0.35 && step.late < 0.05, "急な移動のあと中央で止まる（遅れ\(d)秒・速度\(g)倍）")
}
let fov = FieldOfView.degrees(millimeters: 24)
check(abs(fov.long - 73.7) < 0.5 && abs(fov.short - 45.7) < 0.5, "画角")

func person(_ x: Double, _ y: Double = 0.5, _ w: Double = 0.12, _ h: Double = 0.3) -> PersonPicker.Box { .init(x: x, y: y, width: w, height: h) }
func clothes(_ color: Int, _ light: Int) -> [Float] {
    var v = [Float](repeating: 0, count: 72)
    v[color] = 0.7; v[36] += 0.3; v[64 + light] = 0.8; v[64 + (light + 1) % 8] += 0.2
    return v
}
let red = clothes(30, 3), blue = clothes(50, 2)
var who = PersonPicker(person(0.3), look: red, time: 0)
var right = true
for i in 1...30 {   // 2人がすれ違う
    let t = Double(i) / 30
    if who.pick([person(0.7 - t * 0.4), person(0.3 + t * 0.4)], looks: [blue, red], time: t) != 1 { right = false }
}
check(right, "すれ違っても本人を追う")
check(who.pick([person(0.68)], looks: [blue], time: 1.03) == nil || who.last.x > 0.6, "位置の更新")
who = PersonPicker(person(0.5), look: red, time: 0)
check(who.pick([], looks: [], time: 0.5) == nil && who.pick([person(0.9), person(0.1)], looks: [blue, red], time: 1.5) == 1, "隠れたあと、服の色で本人を見つけ直す")
who = PersonPicker(person(0.55), look: red, time: 0)
who.magnify(4)
check(abs(who.last.x - 0.7) < 1e-9 && who.pick([person(0.72, 0.5, 0.45, 1.0)], looks: [blue], time: 0.1) == 0, "レンズを替えても追い続ける")
let can0 = scene(100, 90)
var lensCan = TemplateTracker(image: can0, centerX: 140.0 / 320, centerY: 0.5, width: 24.0 / 320, height: 36.0 / 180)
lensCan?.magnify(2, width: 320, height: 180)
check(abs((lensCan?.x ?? 0) - 120) < 1e-6 && abs((lensCan?.box(in: can0).width ?? 0) - 48.0 / 320) < 1e-9, "見た目の範囲も画角に合わせる")

for frame in [1.0 / 60, 0.04, 0.1] {
    for (d, g) in [(0.2, 1.0), (0.3, 0.8), (0.3, 1.2), (0.45, 1.0)] {
        let hidden = simulate({ max(0, $0 - 0.5) * 15 }, delay: d, gain: g, frame: frame) { $0 > 3 && $0 < 4 }
        check(hidden.peak < 0.3 && hidden.late < 0.15, "1秒隠れても追い続ける（間隔\(frame)秒・遅れ\(d)秒・速度\(g)倍）")
    }
}

var stall = StallGuard()
_ = stall.report(-13.8, time: 0)
for _ in 0..<25 { stall.push(-50, seconds: 0.04) }
check(stall.report(-13.8, time: 1) && stall.stops(-20, time: 1.1) && !stall.stops(20, time: 1.2) && stall.blocked == 0, "限界に当たったら押し続けない")
for _ in 0..<25 { stall.push(30, seconds: 0.04) }
check(!stall.report(14, time: 2), "動けていれば止めない")
for _ in 0..<25 { stall.push(3, seconds: 0.04) }
check(!stall.report(14, time: 3), "ゆっくりした命令では判定しない")

var button = RecordButton()
check(button.press(.gimbalOnce, recording: false, time: 10) == .photo && button.press(.gimbalTwice, recording: false, time: 12) == .startRecording, "1回で写真、2回で録画開始")
check(button.press(.gimbalTwice, recording: true, time: 14) == .photo && button.press(.gimbalOnce, recording: true, time: 14.3) == .photo, "録画中は何回押しても写真")
button = RecordButton()
check(button.press(.phone, recording: false, time: 10) == .wait && button.press(.phone, recording: false, time: 10.3) == .startRecording
      && !button.settle(time: 10.45), "音量ボタンの2回押しで録画開始")
check(button.press(.phone, recording: false, time: 20) == .wait && button.settle(time: 20.45), "音量ボタン1回は写真")
check(button.press(.phone, recording: false, time: 30) == .wait && button.press(.gimbalOnce, recording: false, time: 30.2) == .photo
      && !button.settle(time: 30.45) && button.press(.phone, recording: false, time: 30.5) == .none, "二重に届いても写真は1枚")
check(HandleReport(handle(0x01, 0, 0x10))?.recordTwice == true && HandleReport(handle(0x01, 0, 0x10))?.record == false, "2回押しの信号")

/// 首の反応をまねて、命令から向きを作る
func record(delay: Double, lag: Double, ratio: Double, command: (Double) -> Double) -> [Response.Sample] {
    var out: [Response.Sample] = []
    var speed = 0.0, angle = 3.0, t = 0.0, next = 0.0
    while t < 8.5 {
        speed += (command(t - delay) * ratio - speed) * 0.005 / lag
        angle += speed * 0.005
        if t >= next {
            out.append(.init(time: t, command: command(t), angle: angle + sin(t * 97) * 0.2))
            next += 1.0 / 30
        }
        t += 0.005
    }
    return out
}
let wiggle: (Double) -> Double = { $0 < 1 ? 0 : $0 < 2 ? 12 : $0 < 4.5 ? 0 : $0 < 5.5 ? -12 : 0 }
for (d, l, r) in [(0.12, 0.1, 1.0), (0.3, 0.15, 0.6), (0.9, 0.5, 1.2), (0.2, 0.1, -1.0)] {
    let found = Response.fit(record(delay: d, lag: l, ratio: r, command: wiggle))
    check(found != nil && abs((found?.total ?? 9) - d - l) < 0.12 && abs((found?.ratio ?? 9) - r) < 0.15, "反応の測定（遅れ\(d)秒・速さ\(r)倍）")
}
check(Response.fit(record(delay: 0.1, lag: 0.1, ratio: 0, command: wiggle)) == nil, "動かなければ測定失敗にする")
for (d, g) in [(0.7, 1.0), (1.2, 1.0), (1.2, 0.6)] {
    let slow = Response(delay: d / 2, lag: 0.15, ratio: g)
    let walk = simulate({ $0 > 0.5 ? 12 : 0 }, delay: d, gain: g, response: slow)
    check(walk.peak < 0.35 && walk.late < 0.15, "反応の遅い首でも、測った値を使えば揺れない（遅れ\(d)秒・速さ\(g)倍）")
}
let pose: [UInt8] = [0x43, 0xf9, 0, 0, 2, 0, 0x86, 0, 0xa1, 0xff, 0, 1, 0x6b, 0xd7, 0x43, 0, 0x79, 0x42, 0, 0, 0xd3, 0, 0xd1, 3,
                     0x09, 0xac, 0x32, 0x3f, 0x18, 0xf9, 0x34, 0xbf, 0x47, 0xe2, 0x2f, 0x3c, 0xbd, 0xb8, 0xe9, 0xbd, 0, 0, 0, 0, 0, 0, 0, 0, 0]
check(gimbalHeading(pose) != nil && gimbalHeading([1, 2]) == nil, "7Pの向きの読み取り")

var direction = DirectionGuard()
var verdict = DirectionGuard.Verdict.watching
for i in 0..<40 where verdict == .watching { verdict = direction.check(error: 0.1 + Double(i) * 0.02, moving: true, time: Double(i) * 0.1) }
check(verdict == .wrong, "逆向きを検知")
direction.reset()
verdict = .watching
for i in 0..<40 where verdict == .watching { verdict = direction.check(error: max(0, 0.3 - Double(i) * 0.02), moving: true, time: Double(i) * 0.1) }
check(verdict == .correct, "正しい向きを確認")

check((try? CubeLUT(text: "LUT_3D_SIZE 2\n" + String(repeating: "0 0.5 1\n", count: 8)))?.rgba.count == 32, "LUT読み込み")
check((try? CubeLUT(text: "LUT_3D_SIZE 3\n0 0 0")) == nil, "壊れたLUTを拒否")

exit(failures == 0 ? 0 : 1)
