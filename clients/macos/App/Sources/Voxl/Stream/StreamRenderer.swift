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
        /// The last whole picture of the stream before, until the new one has its first.
        var last: (stream: VideoStream, picture: [DecodedStripe])?
        /// The machine's tile in the overview.
        var tile: Tile?
        /// The desktop itself is on screen. Only matters while there's a tile.
        var isShown = false

        var current: (stream: VideoStream, picture: [DecodedStripe])? {
            if let stream = canvas.stream, let picture = canvas.picture { return (stream, picture) }
            return last
        }
    }

    private struct Tile: @unchecked Sendable { let layer: CAMetalLayer }

    /// One plane of a stripe for the GPU. `buffer` has to live until it's drawn.
    struct Plane {
        let buffer: CVMetalTexture
        let texture: MTLTexture?
    }
    typealias MakePlane = @Sendable (CVPixelBuffer, _ plane: Int, MTLPixelFormat, CVMetalTextureCache) -> Plane?

    nonisolated(unsafe) let layer = StreamRenderer.makeLayer()
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "voxl.render", qos: .userInteractive)
    // Only used on `queue`.
    private nonisolated(unsafe) var textures: CVMetalTextureCache?
    private let makePlane: MakePlane

    init(makePlane: @escaping MakePlane = StreamRenderer.plane) {
        self.makePlane = makePlane
        CVMetalTextureCacheCreate(nil, nil, Metal.shared.device, nil, &textures)
    }

    static func makeLayer() -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = Metal.shared.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.allowsNextDrawableTimeout = true
        return layer
    }

    /// Draws the machine in its tile too, and only there while the desktop isn't on screen.
    @MainActor func setTile(_ layer: CAMetalLayer?) {
        let tile = layer.map(Tile.init)
        state.withLock { $0.tile = tile }
        redraw()
    }

    func setShown(_ isShown: Bool) { state.withLock { $0.isShown = isShown } }

    /// Called for each stream when its first whole picture has been drawn and handed to the display.
    func setOnPresented(_ call: @escaping @Sendable (_ stream: UInt64) -> Void) {
        state.withLock { $0.onPresented = call }
    }

    /// Video starts over, maybe with another size or other stripes. The picture stays on
    /// screen until the first new one. Any thread.
    func begin(_ stream: VideoStream) {
        state.withLock { s in
            s.last = s.current
            s.canvas.begin(stream)
        }
    }

    /// Video stopped or the connection is gone. The last picture can still be drawn. Any thread.
    func end(stream: UInt64) { state.withLock { $0.canvas.end(stream: stream) } }

    /// New stripes from the decoder. Any thread.
    func show(stream: UInt64, _ stripes: [DecodedStripe]) {
        state.withLock { s in
            for stripe in stripes { s.canvas.add(stripe, stripe: stripe.index, stream: stream) }
            if s.canvas.picture != nil { s.last = nil }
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
        let (hasPicture, tile, isShown) = state.withLock { s in
            if s.current == nil { s.isScheduled = false }
            return (s.isScheduled, s.tile, s.isShown)
        }
        guard hasPicture else { return }
        // Waits for the display if it's behind, so take the newest frame after this.
        let layers = (tile == nil || isShown ? [layer] : []) + (tile.map { [$0.layer] } ?? [])
        let drawables = layers.compactMap { $0.nextDrawable() }
        guard !drawables.isEmpty else {
            let stream = state.withLock { s in
                s.isScheduled = false
                return s.canvas.stream
            }
            if let stream { drew(stream.id, stripes: 0, completed: false) }
            return
        }
        let (current, sharpen) = state.withLock { s in
            s.isScheduled = false
            return (s.current, s.sharpen)
        }
        guard let (stream, stripes) = current else { return }
        guard let textures, let commands = Metal.shared.queue.makeCommandBuffer()
        else { return drew(stream.id, stripes: 0, completed: false) }
        var held: [CVMetalTexture] = []
        var planes: [(DecodedStripe, luma: MTLTexture?, chroma: MTLTexture?)] = []
        for stripe in stripes {
            guard let luma = makePlane(stripe.pixels, 0, .r8Unorm, textures),
                  let chroma = makePlane(stripe.pixels, 1, .rg8Unorm, textures)
            else { continue }
            held += [luma.buffer, chroma.buffer]
            planes.append((stripe, luma.texture, chroma.texture))
        }
        for drawable in drawables {
            guard encode(planes, of: stream, sharpen: sharpen, into: drawable.texture, commands)
            else { return drew(stream.id, stripes: 0, completed: false) }
        }
        let drawn = planes.count { $0.luma != nil && $0.chroma != nil }
        nonisolated(unsafe) let keep = (held, stripes)
        commands.addCompletedHandler { [weak self] done in
            _ = keep
            self?.drew(stream.id, stripes: drawn, completed: done.status == .completed)
        }
        for drawable in drawables { commands.present(drawable) }
        commands.commit()
    }

    /// Adds the drawing of a whole picture, scaled to fit the target. False if that's impossible.
    private func encode(
        _ planes: [(DecodedStripe, luma: MTLTexture?, chroma: MTLTexture?)], of stream: VideoStream, sharpen: Bool,
        into target: MTLTexture, _ commands: MTLCommandBuffer
    ) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let fit = DesktopFit(
                  desktopWidth: stream.width, desktopHeight: stream.height,
                  viewWidth: Double(target.width), viewHeight: Double(target.height)),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
        else { return false }
        encoder.setRenderPipelineState(Metal.shared.pipeline)
        let size = CGSize(width: target.width, height: target.height)
        for (stripe, luma, chroma) in planes {
            let height = CVPixelBufferGetHeight(stripe.pixels)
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
            encoder.setFragmentTexture(luma, index: 0)
            encoder.setFragmentTexture(chroma, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        return true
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
