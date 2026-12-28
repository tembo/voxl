import CoreVideo
import Metal
import QuartzCore
import Synchronization
import VoxlKit

/// Draws a machine's desktop into a Metal layer whenever a frame arrives or the layer
/// changes size. A still screen costs nothing.
final class StreamRenderer: Sendable {
    /// Where to draw, in the layer's pixels.
    struct Target: Equatable {
        var desktopWidth = 0
        var desktopHeight = 0
        /// The desktop's rectangle in the drawable.
        var rect = CGRect.zero
    }

    private struct State {
        var target = Target()
        /// The latest picture of each stripe: a frame only has the ones that changed.
        var stripes: [Int: DecodedStripe] = [:]
        var isScheduled = false
        var onFirstFrame: (@Sendable () -> Void)?
    }

    nonisolated(unsafe) let layer = CAMetalLayer()
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "voxl.render", qos: .userInteractive)
    // Only used on `queue`.
    private nonisolated(unsafe) var textures: CVMetalTextureCache?

    init() {
        layer.device = Metal.shared.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer.allowsNextDrawableTimeout = true
        CVMetalTextureCacheCreate(nil, nil, Metal.shared.device, nil, &textures)
    }

    /// Called once with the first picture.
    func setOnFirstFrame(_ call: @escaping @Sendable () -> Void) { state.withLock { $0.onFirstFrame = call } }

    /// New stripes from the decoder. Any thread.
    func show(_ stripes: [DecodedStripe]) {
        let first = state.withLock { s in
            for stripe in stripes { s.stripes[stripe.index] = stripe }
            defer { s.onFirstFrame = nil }
            return s.onFirstFrame
        }
        first?()
        schedule()
    }

    func setTarget(_ target: Target) {
        let changed = state.withLock { s in
            guard s.target != target else { return false }
            // A new desktop size: the old stripes don't belong to it. The picture stays on
            // screen until the first new frame.
            if (s.target.desktopWidth, s.target.desktopHeight) != (target.desktopWidth, target.desktopHeight) {
                s.stripes.removeAll()
            }
            s.target = target
            return true
        }
        if changed { schedule() }
    }

    /// Draws soon. Frames that arrive meanwhile are drawn together: the newest wins.
    private func schedule() {
        let start = state.withLock { s in
            defer { s.isScheduled = true }
            return !s.isScheduled
        }
        if start { queue.async { [self] in draw() } }
    }

    private func draw() {
        // Waits for the display if it's behind, so take the newest frame after this.
        guard let drawable = layer.nextDrawable() else {
            state.withLock { $0.isScheduled = false }
            return
        }
        let (target, stripes) = state.withLock { s in
            s.isScheduled = false
            return (s.target, s.stripes.values.sorted { $0.y < $1.y })
        }
        guard target.desktopHeight > 0, !stripes.isEmpty, let textures else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let commands = Metal.shared.queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        encoder.setRenderPipelineState(Metal.shared.pipeline)
        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        var held: [CVMetalTexture] = []
        for stripe in stripes {
            let height = CVPixelBufferGetHeight(stripe.pixels)
            guard let luma = texture(stripe.pixels, plane: 0, .r8Unorm, textures),
                  let chroma = texture(stripe.pixels, plane: 1, .rg8Unorm, textures)
            else { continue }
            held += [luma, chroma]
            let scale = target.rect.height / CGFloat(target.desktopHeight)
            var uniforms = Metal.Uniforms(
                rect: SIMD4(
                    Float(target.rect.minX / size.width), Float((target.rect.minY + CGFloat(stripe.y) * scale) / size.height),
                    Float(target.rect.width / size.width), Float(CGFloat(height) * scale / size.height)),
                // Averages neighbours when the desktop is shown smaller than it is.
                spread: scale < 0.99 ? Float(0.25 / scale) : 0,
                matrix: Self.usesBT709(stripe.pixels) ? 1 : 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Metal.Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Metal.Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        nonisolated(unsafe) let keep = (held, stripes)
        commands.addCompletedHandler { _ in _ = keep }
        commands.present(drawable)
        commands.commit()
    }

    private func texture(
        _ pixels: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat, _ cache: CVMetalTextureCache
    ) -> CVMetalTexture? {
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixels, nil, format, CVPixelBufferGetWidthOfPlane(pixels, plane),
            CVPixelBufferGetHeightOfPlane(pixels, plane), plane, &out)
        return out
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
    struct Uniforms { float4 rect; float spread; int matrix; };
    struct Corner { float4 position [[position]]; float2 uv; };

    vertex Corner corner(uint i [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 uv = float2(i & 1, i >> 1);
        float2 p = u.rect.xy + uv * u.rect.zw;
        return { float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1), uv };
    }

    fragment float4 nv12(Corner in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                         texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 px = u.spread / float2(luma.get_width(), luma.get_height());
        float y = 0; float2 c = 0;
        for (int i = 0; i < 4; i++) {
            float2 uv = in.uv + px * float2(i & 1 ? 1 : -1, i & 2 ? 1 : -1);
            y += luma.sample(s, uv).r / 4;
            c += chroma.sample(s, uv).rg / 4;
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
