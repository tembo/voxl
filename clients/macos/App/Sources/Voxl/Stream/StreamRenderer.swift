import CoreVideo
import Metal
import QuartzCore
import Synchronization
import VoxlKit
import VoxlProtocol

/// Draws a machine's desktop into a Metal layer whenever a frame arrives or the layer
/// changes size. A still screen costs nothing.
final class StreamRenderer: Sendable {
    private struct State {
        var canvas = StreamCanvas<DecodedStripe>()
        var isScheduled = false
        var sharpen = false
        var onPresented: (@Sendable (_ stream: UInt64) -> Void)?
    }

    /// One plane of a stripe for the GPU. `buffer` has to live until it's drawn.
    struct Plane {
        let buffer: CVMetalTexture
        let texture: MTLTexture?
    }
    typealias MakePlane = @Sendable (CVPixelBuffer, _ plane: Int, MTLPixelFormat, CVMetalTextureCache) -> Plane?

    nonisolated(unsafe) let layer = CAMetalLayer()
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "voxl.render", qos: .userInteractive)
    // Only used on `queue`.
    private nonisolated(unsafe) var textures: CVMetalTextureCache?
    private let makePlane: MakePlane

    init(makePlane: @escaping MakePlane = StreamRenderer.plane) {
        self.makePlane = makePlane
        layer.device = Metal.shared.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.allowsNextDrawableTimeout = true
        CVMetalTextureCacheCreate(nil, nil, Metal.shared.device, nil, &textures)
    }

    /// Called for each stream when its first whole picture has been drawn and handed to the display.
    func setOnPresented(_ call: @escaping @Sendable (_ stream: UInt64) -> Void) {
        state.withLock { $0.onPresented = call }
    }

    /// Video starts over, maybe with another size or other stripes. The picture stays on
    /// screen until the first new one. Any thread.
    func begin(_ stream: VideoStream) { state.withLock { $0.canvas.begin(stream) } }

    /// Video stopped or the connection is gone. The last picture can still be drawn. Any thread.
    func end(stream: UInt64) { state.withLock { $0.canvas.end(stream: stream) } }

    /// New stripes from the decoder. Any thread.
    func show(stream: UInt64, _ stripes: [DecodedStripe]) {
        state.withLock { s in
            for stripe in stripes { s.canvas.add(stripe, stripe: stripe.index, stream: stream) }
        }
        redraw()
    }

    func setSharpening(_ enabled: Bool) {
        state.withLock { $0.sharpen = enabled }
        redraw()
    }

    /// Draws soon. Frames that arrive meanwhile are drawn together: the newest wins.
    func redraw() {
        let start = state.withLock { s in
            defer { s.isScheduled = true }
            return !s.isScheduled
        }
        if start { queue.async { [self] in draw() } }
    }

    private func draw() {
        let hasPicture = state.withLock { s in
            if s.canvas.picture == nil { s.isScheduled = false }
            return s.isScheduled
        }
        guard hasPicture else { return }
        // Waits for the display if it's behind, so take the newest frame after this.
        guard let drawable = layer.nextDrawable() else {
            let stream = state.withLock { s in
                s.isScheduled = false
                return s.canvas.stream
            }
            if let stream { drew(stream.id, stripes: 0, completed: false) }
            return
        }
        let (stream, picture, sharpen) = state.withLock { s in
            s.isScheduled = false
            return (s.canvas.stream, s.canvas.picture, s.sharpen)
        }
        guard let stream, let stripes = picture else { return }
        guard let textures,
              let fit = DesktopFit(
                  desktopWidth: stream.width, desktopHeight: stream.height,
                  viewWidth: Double(drawable.texture.width), viewHeight: Double(drawable.texture.height))
        else { return drew(stream.id, stripes: 0, completed: false) }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let commands = Metal.shared.queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
        else { return drew(stream.id, stripes: 0, completed: false) }
        encoder.setRenderPipelineState(Metal.shared.pipeline)
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        var held: [CVMetalTexture] = []
        var drawn = 0
        for stripe in stripes {
            let height = CVPixelBufferGetHeight(stripe.pixels)
            guard let luma = makePlane(stripe.pixels, 0, .r8Unorm, textures),
                  let chroma = makePlane(stripe.pixels, 1, .rg8Unorm, textures)
            else { continue }
            held += [luma.buffer, chroma.buffer]
            if luma.texture != nil, chroma.texture != nil { drawn += 1 }
            let scale = fit.height / Double(stream.height)
            var uniforms = Metal.Uniforms(
                rect: SIMD4(
                    Float(fit.x / size.width), Float((fit.y + Double(stripe.y) * scale) / size.height),
                    Float(fit.width / size.width), Float(Double(height) * scale / size.height)),
                // Averages neighbours when the desktop is shown smaller than it is.
                spread: scale < 0.99 ? Float(0.25 / scale) : 0,
                matrix: Self.usesBT709(stripe.pixels) ? 1 : 0,
                sharpen: sharpen && scale > 1 ? 1 : 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Metal.Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Metal.Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(luma.texture, index: 0)
            encoder.setFragmentTexture(chroma.texture, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        nonisolated(unsafe) let keep = (held, stripes)
        commands.addCompletedHandler { [weak self, drawn] done in
            _ = keep
            self?.drew(stream.id, stripes: drawn, completed: done.status == .completed)
        }
        commands.present(drawable)
        commands.commit()
    }

    /// A draw is over. Until the stream's first whole picture, one that isn't is tried again.
    private func drew(_ stream: UInt64, stripes: Int, completed: Bool) {
        let (next, onPresented) = state.withLock { s in
            (s.canvas.drew(stream: stream, stripes: stripes, completed: completed), s.onPresented)
        }
        switch next {
        case .nothing: break
        case .presented: onPresented?(stream)
        case .retry(let delay):
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, state.withLock({ $0.canvas.retry(stream: stream) }) else { return }
                redraw()
            }
        }
    }

    @Sendable static func plane(
        _ pixels: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, _ cache: CVMetalTextureCache
    ) -> Plane? {
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixels, nil, format, CVPixelBufferGetWidthOfPlane(pixels, plane),
            CVPixelBufferGetHeightOfPlane(pixels, plane), plane, &out)
        return out.map { Plane(buffer: $0, texture: CVMetalTextureGetTexture($0)) }
    }

    /// x264 streams use the BT.601 matrix, hardware encoders often BT.709. The stream says.
    private static func usesBT709(_ pixels: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String
            == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
    }
}

/// The device, queue and shader every machine's renderer shares.
private struct Metal: @unchecked Sendable {
    struct Uniforms {
        var rect: SIMD4<Float>
        var spread: Float
        var matrix: Int32
        var sharpen: Int32
    }

    static let shared = Metal()
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState

    private init() {
        // Every Mac this app runs on has Metal, and the shader below is fixed.
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        let library = try! device.makeLibrary(source: Self.source, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "corner")
        d.fragmentFunction = library.makeFunction(name: "nv12")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try! device.makeRenderPipelineState(descriptor: d)
    }

    // In the source, not a .metal file: `swift build` doesn't compile those.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Uniforms { float4 rect; float spread; int matrix; int sharpen; };
    struct Corner { float4 position [[position]]; float2 uv; };

    vertex Corner corner(uint i [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 uv = float2(i & 1, i >> 1);
        float2 p = u.rect.xy + uv * u.rect.zw;
        return { float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1), uv };
    }

    fragment float4 nv12(Corner in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                         texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 texels = float2(luma.get_width(), luma.get_height());
        float y = 0; float2 c = 0;
        if (u.sharpen) {
            // Steepen interpolation between source pixels without moving their centers.
            float2 p = in.uv * texels - 0.5;
            float2 f = fract(p);
            float2 uv = (floor(p) + mix(f, f * f * (3.0 - 2.0 * f), 0.65) + 0.5) / texels;
            float2 stepX = float2(1.0 / texels.x, 0);
            float2 stepY = float2(0, 1.0 / texels.y);
            y = luma.sample(s, uv).r;
            float4 neighbors = float4(luma.sample(s, uv - stepX).r, luma.sample(s, uv + stepX).r,
                                      luma.sample(s, uv - stepY).r, luma.sample(s, uv + stepY).r);
            // Limit halos around HUD text. Fade the correction at stripe boundaries.
            float detail = y - dot(neighbors, float4(0.25));
            float edge = min(in.uv.y, 1.0 - in.uv.y) * texels.y;
            y += smoothstep(0.5, 1.5, edge) * clamp(detail * 0.72, -0.045, 0.045);
            c = chroma.sample(s, in.uv).rg;
        } else {
            float2 px = u.spread / texels;
            for (int i = 0; i < 4; i++) {
                float2 uv = in.uv + px * float2(i & 1 ? 1 : -1, i & 2 ? 1 : -1);
                y += luma.sample(s, uv).r / 4;
                c += chroma.sample(s, uv).rg / 4;
            }
        }
        y = (y * 255 - 16) / 219;
        c = (c * 255 - 128) / 224;
        float3 rgb = u.matrix
            ? float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x)
            : float3(y + 1.402 * c.y, y - 0.344136 * c.x - 0.714136 * c.y, y + 1.772 * c.x);
        return float4(saturate(rgb), 1);
    }
    """
}
