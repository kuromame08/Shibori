import AVFoundation
import MetalKit

/// 撮影映像の表示。モニター用の加工は表示だけに掛かり、録画には影響しない。
@MainActor
final class PreviewRenderer: NSObject, MTKViewDelegate {
    struct Assist: Equatable {
        var zebra = false, peaking = false, falseColor = false, logAssist = true, lut = false
        var zebraLevel = 0.95
        var squeeze = 1.0
    }

    let view: MTKView
    var assist = Assist()              // メインスレッドで読み書きする
    /// 表示映像の縦横比（回転後）
    private(set) var aspect: CGFloat = 16 / 9
    var onAspect: ((CGFloat) -> Void)?

    private let commands: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var cache: CVMetalTextureCache?
    private var lutTexture: MTLTexture?
    nonisolated(unsafe) private var pixels: CVPixelBuffer?   // lock で保護
    private var color = ColorMode.rec709
    private var mirrored = false
    nonisolated(unsafe) private var drawPending = false       // lock で保護
    nonisolated private let lock = NSLock()

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        view = MTKView(frame: .zero, device: device)
        commands = device?.makeCommandQueue()
        super.init()
        guard let device else { return }
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.delegate = self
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

    nonisolated func setColor(_ c: ColorMode) { DispatchQueue.main.async { self.color = c } }

    /// フロントカメラは画面だけ鏡写しにする
    nonisolated func setMirrored(_ on: Bool) { DispatchQueue.main.async { self.mirrored = on } }

    func setLUT(_ cube: CubeLUT?) {
        guard let cube, let device = view.device else { lutTexture = nil; return }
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
        lutTexture = texture
    }

    /// どのスレッドからでも呼べる。描画が遅れたら古いコマは捨てる。
    nonisolated func show(_ buffer: CVPixelBuffer) {
        lock.lock()
        pixels = buffer
        let skip = drawPending
        drawPending = true
        lock.unlock()
        if skip { return }
        DispatchQueue.main.async {
            self.lock.lock()
            self.drawPending = false
            self.lock.unlock()
            self.view.draw()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache else { return nil }
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format,
                                                  CVPixelBufferGetWidthOfPlane(buffer, plane),
                                                  CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &out)
        return out
    }

    func draw(in view: MTKView) {
        lock.lock()
        let current = pixels
        lock.unlock()
        guard let buffer = current, CVPixelBufferGetPlaneCount(buffer) == 2, let pipeline,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let eight = type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let full = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard let yRef = texture(buffer, plane: 0, format: eight ? .r8Unorm : .r16Unorm),
              let cRef = texture(buffer, plane: 1, format: eight ? .rg8Unorm : .rg16Unorm),
              let y = CVMetalTextureGetTexture(yRef), let c = CVMetalTextureGetTexture(cRef),
              let command = commands?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }

        let w = CGFloat(CVPixelBufferGetWidth(buffer)), h = CGFloat(CVPixelBufferGetHeight(buffer))
        let ratio = w / h * (w >= h ? assist.squeeze : 1 / assist.squeeze)
        if abs(ratio - aspect) > 0.001 { aspect = ratio; onAspect?(ratio) }
        let size = view.drawableSize
        let fit = min(size.width / ratio, size.height)
        let vw = fit * ratio
        encoder.setViewport(MTLViewport(originX: Double((size.width - vw) / 2), originY: Double((size.height - fit) / 2),
                                        width: Double(vw), height: Double(fit), znear: 0, zfar: 1))
        func flag(_ on: Bool) -> Float { on ? 1 : 0 }
        var p: [Float] = [
            flag(eight), flag(full), flag(color.needs10bit),
            flag(color.isLog && assist.logAssist && !(assist.lut && lutTexture != nil)),
            flag(assist.lut && lutTexture != nil), flag(assist.zebra), Float(assist.zebraLevel),
            flag(assist.peaking), flag(assist.falseColor), flag(mirrored)
        ]
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(c, index: 1)
        encoder.setFragmentTexture(lutTexture, index: 2)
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
