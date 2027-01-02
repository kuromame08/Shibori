import AVFoundation
import MetalKit
import UIKit

/// 標準プレビューと自前描画を重ねて置く入れ物
final class PreviewContainer: UIView {
    let metal = MetalView()
    private(set) var layers: [AVCaptureVideoPreviewLayer] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        addSubview(metal)
    }

    required init?(coder: NSCoder) { nil }

    func setLayers(_ next: [AVCaptureVideoPreviewLayer]) {
        for l in layers where !next.contains(where: { $0 === l }) { l.removeFromSuperlayer() }
        for l in next where l.superlayer !== layer {
            l.videoGravity = .resizeAspect
            layer.insertSublayer(l, at: 0)
        }
        layers = next
        arrange()
    }

    private func arrange() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layers.forEach { $0.frame = bounds }
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        metal.frame = bounds
        arrange()
    }
}

final class MetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? 3
        contentScaleFactor = scale
        metalLayer.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }
}

/// 撮影映像の表示。モニター用の加工は表示だけに掛かり、録画には影響しない。
/// 加工が要らないときは標準プレビューをそのまま見せ、遅れを最小にする。
@MainActor
final class PreviewRenderer: NSObject {
    struct Assist: Equatable {
        var zebra = false, peaking = false, falseColor = false, logAssist = true, lut = false
        var zebraLevel = 0.95
        var squeeze = 1.0
    }

    /// 描画に使う状態。lock で保護する。
    private struct State {
        var assist = Assist()
        var color = ColorMode.rec709
        var mirrored = false
        var lut: MTLTexture?
        var pixels: CVPixelBuffer?
        var scheduled = false
        var aspect: CGFloat = 16 / 9

        /// 標準プレビューだけで足りるか
        var direct: Bool {
            !assist.zebra && !assist.peaking && !assist.falseColor && assist.squeeze == 1
                && !(assist.lut && lut != nil) && !(color.isLog && assist.logAssist)
        }
    }

    let view = PreviewContainer(frame: .zero)
    var onAspect: ((CGFloat) -> Void)?
    var assist = Assist() {
        didSet {
            let next = assist
            change { $0.assist = next }
            refreshMode()
        }
    }

    nonisolated private let lock = NSLock()
    nonisolated(unsafe) private var state = State()
    nonisolated private let renderQueue = DispatchQueue(label: "preview.render", qos: .userInteractive)
    nonisolated private let metalLayer: CAMetalLayer
    nonisolated private let device: MTLDevice?
    nonisolated private let commands: MTLCommandQueue?
    nonisolated(unsafe) private var pipeline: MTLRenderPipelineState?
    nonisolated(unsafe) private var cache: CVMetalTextureCache?
    private var activeLayer: AVCaptureVideoPreviewLayer?

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        commands = device?.makeCommandQueue()
        metalLayer = view.metal.metalLayer
        super.init()
        guard let device else { return }
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        // 画面に出るのを待つ枚数を減らして遅れを縮める
        metalLayer.maximumDrawableCount = 2
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        do {
            let library = try device.makeLibrary(source: Self.shader, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "vert")
            d.fragmentFunction = library.makeFunction(name: "frag")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: d)
        } catch {
            assertionFailure("\(error)")
        }
    }

    nonisolated private func change(_ edit: (inout State) -> Void) {
        lock.lock()
        edit(&state)
        lock.unlock()
    }

    nonisolated private func read() -> State {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    private func refreshMode() {
        let direct = read().direct
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.metal.isHidden = direct
        view.layers.forEach { $0.isHidden = !direct || $0 !== activeLayer }
        CATransaction.commit()
    }

    /// 起動中のカメラのプレビューを並べ、使っている1つだけを見せる。
    nonisolated func setPreviews(_ layers: [AVCaptureVideoPreviewLayer], active: AVCaptureVideoPreviewLayer) {
        DispatchQueue.main.async {
            self.activeLayer = active
            self.view.setLayers(layers)
            self.refreshMode()
        }
    }

    nonisolated func setColor(_ c: ColorMode) {
        change { $0.color = c }
        DispatchQueue.main.async { self.refreshMode() }
    }

    /// フロントカメラは画面だけ鏡写しにする
    nonisolated func setMirrored(_ on: Bool) { change { $0.mirrored = on } }

    func setLUT(_ cube: CubeLUT?) {
        defer { refreshMode() }
        guard let cube, let device else { change { $0.lut = nil }; return }
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .rgba16Float
        d.width = cube.size
        d.height = cube.size
        d.depth = cube.size
        d.usage = .shaderRead
        let half = cube.rgba.map { Float16($0) }
        let texture = device.makeTexture(descriptor: d)
        half.withUnsafeBytes { raw in
            texture?.replace(region: MTLRegionMake3D(0, 0, 0, cube.size, cube.size, cube.size), mipmapLevel: 0, slice: 0,
                             withBytes: raw.baseAddress!, bytesPerRow: cube.size * 8, bytesPerImage: cube.size * cube.size * 8)
        }
        change { $0.lut = texture }
    }

    /// どのスレッドからでも呼べる。描画が遅れたら古いコマは捨て、いつも最新を出す。
    nonisolated func show(_ buffer: CVPixelBuffer) {
        let w = CGFloat(CVPixelBufferGetWidth(buffer)), h = CGFloat(CVPixelBufferGetHeight(buffer))
        var start = false
        var changed: CGFloat?
        change { s in
            let ratio = w / h * (w >= h ? s.assist.squeeze : 1 / s.assist.squeeze)
            if abs(ratio - s.aspect) > 0.001 { s.aspect = ratio; changed = ratio }
            if s.direct { s.pixels = nil; return }
            s.pixels = buffer
            if !s.scheduled { s.scheduled = true; start = true }
        }
        if let changed { DispatchQueue.main.async { self.onAspect?(changed) } }
        if start { renderQueue.async { self.render() } }
    }

    nonisolated private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache else { return nil }
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format,
                                                  CVPixelBufferGetWidthOfPlane(buffer, plane),
                                                  CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &out)
        return out
    }

    nonisolated private func render() {
        // 描く場所が空くのを待ってから、その時点で一番新しいコマを取る
        let drawable = metalLayer.nextDrawable()
        var s = State()
        change { $0.scheduled = false; s = $0 }
        guard let drawable, let buffer = s.pixels, CVPixelBufferGetPlaneCount(buffer) == 2, let pipeline else { return }
        let assist = s.assist
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let eight = type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let full = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let yRef = texture(buffer, plane: 0, format: eight ? .r8Unorm : .r16Unorm),
              let cRef = texture(buffer, plane: 1, format: eight ? .rg8Unorm : .rg16Unorm),
              let y = CVMetalTextureGetTexture(yRef), let c = CVMetalTextureGetTexture(cRef),
              let command = commands?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }

        let width = CGFloat(drawable.texture.width), height = CGFloat(drawable.texture.height)
        let fit = min(width / s.aspect, height)
        let vw = fit * s.aspect
        encoder.setViewport(MTLViewport(originX: Double((width - vw) / 2), originY: Double((height - fit) / 2),
                                        width: Double(vw), height: Double(fit), znear: 0, zfar: 1))
        func flag(_ on: Bool) -> Float { on ? 1 : 0 }
        let usesLUT = assist.lut && s.lut != nil
        var p: [Float] = [
            flag(eight), flag(full), flag(s.color.needs10bit), flag(s.color.isLog && assist.logAssist && !usesLUT),
            flag(usesLUT), flag(assist.zebra), Float(assist.zebraLevel),
            flag(assist.peaking), flag(assist.falseColor), flag(s.mirrored)
        ]
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(c, index: 1)
        encoder.setFragmentTexture(s.lut, index: 2)
        encoder.setFragmentBytes(&p, length: MemoryLayout<Float>.stride * p.count, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        // GPUが読み終わるまで元の映像を保持する
        command.addCompletedHandler { @Sendable _ in withExtendedLifetime((buffer, yRef, cRef)) {} }
        command.present(drawable)
        command.commit()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V vert(uint i [[vertex_id]]) {
        float2 p = float2(i & 1, i >> 1);
        V o; o.pos = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1); o.uv = p; return o;
    }
    static float3 logToLinear(float3 v) {
        const float r0 = -0.05641088, rt = 0.01, c = 47.28711236, b = 0.00964052, g = 0.08550479, d = 0.69336945;
        const float pt = c * (rt - r0) * (rt - r0);
        float3 hi = exp2((v - d) / g) - b;
        float3 lo = sqrt(max(v, 0.0) / c) + r0;
        return select(lo, hi, v >= pt);
    }
    fragment float4 frag(V in [[stage_in]], constant float *p [[buffer(0)]],
                         texture2d<float> yT [[texture(0)]], texture2d<float> cT [[texture(1)]],
                         texture3d<float> lut [[texture(2)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = in.uv;
        if (p[9] > 0.5) uv.x = 1.0 - uv.x;
        bool eight = p[0] > 0.5, full = p[1] > 0.5, wide = p[2] > 0.5;
        float k = eight ? 1.0 : 65535.0 / 65472.0;
        float top = eight ? 255.0 : 1023.0, u = eight ? 1.0 : 4.0;
        float yo = full ? 0.0 : 16.0 * u / top, ys = full ? 1.0 : top / (219.0 * u);
        float cs = full ? 1.0 : top / (224.0 * u);
        float Y = (yT.sample(s, uv).r * k - yo) * ys;
        float2 C = (cT.sample(s, uv).rg * k - 128.0 * u / top) * cs;
        float3 rgb = wide
            ? float3(Y + 1.4746 * C.y, Y - 0.16455 * C.x - 0.57135 * C.y, Y + 1.8814 * C.x)
            : float3(Y + 1.5748 * C.y, Y - 0.18732 * C.x - 0.46812 * C.y, Y + 1.8556 * C.x);
        rgb = saturate(rgb);
        if (p[3] > 0.5) {
            float3 l = logToLinear(rgb);
            l = float3(dot(l, float3(1.6605, -0.5876, -0.0728)),
                       dot(l, float3(-0.1246, 1.1329, -0.0083)),
                       dot(l, float3(-0.0182, -0.1006, 1.1187)));
            l = max(l, 0.0);
            l = l * (1.0 + l / 16.0) / (1.0 + l * 0.6);
            rgb = saturate(pow(l, 1.0 / 2.2));
        }
        if (p[4] > 0.5) {
            float n = lut.get_width();
            rgb = saturate(lut.sample(s, rgb * (n - 1.0) / n + 0.5 / n).rgb);
        }
        if (p[8] > 0.5) {
            float3 f = float3(Y);
            if (Y < 0.03) f = float3(0.45, 0.0, 0.6);
            else if (Y < 0.10) f = float3(0.0, 0.25, 0.9);
            else if (Y > 0.38 && Y < 0.44) f = float3(0.1, 0.75, 0.2);
            else if (Y > 0.52 && Y < 0.58) f = float3(1.0, 0.55, 0.65);
            else if (Y > 0.97) f = float3(1.0, 0.0, 0.0);
            else if (Y > 0.90) f = float3(1.0, 0.85, 0.0);
            rgb = f;
        }
        if (p[7] > 0.5) {
            float2 t = 1.0 / float2(yT.get_width(), yT.get_height());
            float gx = yT.sample(s, uv + float2(t.x, 0)).r - yT.sample(s, uv - float2(t.x, 0)).r;
            float gy = yT.sample(s, uv + float2(0, t.y)).r - yT.sample(s, uv - float2(0, t.y)).r;
            if (length(float2(gx, gy)) > 0.10) rgb = float3(1.0, 0.15, 0.1);
        }
        if (p[5] > 0.5 && Y >= p[6] && fract((in.pos.x + in.pos.y) / 16.0) < 0.5) rgb = float3(0.05);
        return float4(rgb, 1);
    }
    """
}
