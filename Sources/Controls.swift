import SwiftUI

extension Color {
    static let amber = Color(red: 1, green: 0.69, blue: 0.18)
}

/// 6枚羽根の絞り。実際のF値に合わせて開口部が変わる録画ボタン。
struct IrisButton: View {
    let aperture: Double
    let recording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 3)
                Circle().fill(recording ? Color.red : Color(white: 0.26)).padding(6)
                Blades(opening: opening).stroke(.black, lineWidth: 1.5).padding(6).clipShape(Circle().inset(by: 6))
                Opening(size: opening).fill(recording ? .white : .red).padding(6)
            }
            .frame(width: 72, height: 72)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.2), value: opening)
        .accessibilityLabel(recording ? "録画を停止" : "録画を開始")
    }

    private var opening: CGFloat { CGFloat(min(0.78, max(0.24, 1.15 / max(aperture, 1)))) }
}

private func hexagon(_ rect: CGRect, _ size: CGFloat) -> [CGPoint] {
    (0..<6).map { i in
        let a = CGFloat(i) * .pi / 3 + 0.2
        let r = rect.width / 2 * size
        return CGPoint(x: rect.midX + cos(a) * r, y: rect.midY + sin(a) * r)
    }
}

private struct Opening: Shape {
    var size: CGFloat
    var animatableData: CGFloat { get { size } set { size = newValue } }
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.addLines(hexagon(rect, size))
        p.closeSubpath()
        return p
    }
}

private struct Blades: Shape {
    var opening: CGFloat
    var animatableData: CGFloat { get { opening } set { opening = newValue } }
    func path(in rect: CGRect) -> Path {
        let h = hexagon(rect, opening)
        var p = Path()
        for i in 0..<6 {
            let a = h[i], b = h[(i + 1) % 6]
            let k = rect.width / max(hypot(b.x - a.x, b.y - a.y), 1)
            p.move(to: a)
            p.addLine(to: CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))
        }
        return p
    }
}

/// 左右になぞって値を選ぶ目盛り
struct Ruler: View {
    let count: Int
    let index: Int
    let major: (Int) -> Bool
    let onChange: (Int) -> Void
    @State private var start: Int?
    private let gap: CGFloat = 11

    var body: some View {
        Canvas { context, size in
            let mid = size.width / 2
            let visible = Int(mid / gap) + 1
            for i in max(0, index - visible)...max(0, min(count - 1, index + visible)) {
                let x = mid + CGFloat(i - index) * gap
                let tall = major(i)
                var line = Path()
                line.move(to: CGPoint(x: x, y: size.height))
                line.addLine(to: CGPoint(x: x, y: size.height - (tall ? 20 : 11)))
                let fade = 1 - abs(x - mid) / mid
                context.stroke(line, with: .color(.white.opacity(0.25 + 0.7 * fade)), lineWidth: tall ? 2 : 1)
            }
            var needle = Path()
            needle.move(to: CGPoint(x: mid, y: 0))
            needle.addLine(to: CGPoint(x: mid, y: size.height))
            context.stroke(needle, with: .color(.amber), lineWidth: 2)
        }
        .frame(height: 34)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { g in
                    let from = start ?? index
                    if start == nil { start = from }
                    let next = min(max(from - Int((g.translation.width / gap).rounded()), 0), count - 1)
                    if next != index { onChange(next) }
                }
                .onEnded { _ in start = nil }
        )
        .sensoryFeedback(.selection, trigger: index)
    }
}

/// 押している間だけ動くボタン
struct HoldButton: View {
    let title: String
    let label: String
    let onHold: (Bool) -> Void
    @State private var held = false

    var body: some View {
        Text(title)
            .font(.system(size: 15, weight: .semibold))
            .frame(width: 44, height: 44)
            .background(held ? Color.amber : Color.black.opacity(0.55), in: Circle())
            .foregroundStyle(held ? .black : .white)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !held { held = true; onHold(true) } }
                    .onEnded { _ in held = false; onHold(false) }
            )
            .accessibilityLabel(label)
    }
}

struct AudioMeter: View {
    let levels: [Float]
    var body: some View {
        VStack(spacing: 3) {
            ForEach(levels.indices, id: \.self) { i in
                let v = CGFloat(min(max((levels[i] + 60) / 60, 0), 1))
                Capsule().fill(.white.opacity(0.2)).frame(width: 90, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(levels[i] > -3 ? .red : levels[i] > -18 ? Color.amber : .green).frame(width: 90 * v, height: 4)
                    }
            }
        }
        .accessibilityLabel("音声レベル")
    }
}

struct Histogram: View {
    let bins: [Float]
    var body: some View {
        Canvas { context, size in
            guard bins.count > 1 else { return }
            var p = Path()
            p.move(to: CGPoint(x: 0, y: size.height))
            for (i, v) in bins.enumerated() {
                p.addLine(to: CGPoint(x: size.width * CGFloat(i) / CGFloat(bins.count - 1), y: size.height * CGFloat(1 - v)))
            }
            p.addLine(to: CGPoint(x: size.width, y: size.height))
            context.fill(p, with: .color(.white.opacity(0.75)))
        }
        .frame(width: 90, height: 32)
        .background(.black.opacity(0.4))
        .accessibilityLabel("ヒストグラム")
    }
}
