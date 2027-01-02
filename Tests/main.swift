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
var growing = newCan()
var grew = true
for i in 1...20 where growing?.update(scene(100, 90, size: 1 + Double(i) * 0.03)) == nil { grew = false }
check(grew && (growing?.scale ?? 0) > 1.3, "近づいて大きくなっても追える")

func simulate(_ subject: (Double) -> Double, delay: Double, gain: Double) -> (peak: Double, late: Double) {
    var control = AxisController()
    let dt = 0.005, fov = 45.0
    var t = 0.0, angle = 0.0, speed = 0.0, nextFrame = 0.0
    var past: [(Double, Double)] = []
    var commands: [(Double, Double)] = []
    var peak = 0.0, late = 0.0
    while t < 8 {
        past.append((subject(t), angle))
        if t >= nextFrame {
            let p = past[max(0, past.count - 1 - Int(delay / 2 / dt))]
            commands.append((t + delay / 2, control.update(error: p.0 - p.1, time: t)))
            nextFrame += 0.04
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
