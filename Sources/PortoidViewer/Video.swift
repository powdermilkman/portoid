import PortoidTunnel
import CoreMedia
import CoreVideo
import Foundation
import Metal
import QuartzCore
import simd
import VideoToolbox

/// H.264 / H.265 Annex-B packets from the phone → hardware decode (VideoToolbox) →
/// NV12 CVPixelBuffers (IOSurface-backed, so Metal can use them without a copy).
final class VideoDecoder {
    enum Codec { case h264, h265 }
    let codec: Codec
    var onFrame: ((CVPixelBuffer, Int64) -> Void)?   // frame, capture time on the phone (µs)

    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var paramSets: [Data] = []

    init(codecID: UInt32) {
        codec = codecID == 0x6832_3635 ? .h265 : .h264  // "h265" : "h264"
    }

    /// Split Annex-B into NAL units (without start codes).
    private static func nals(_ data: Data) -> [Data] {
        var out: [Data] = []
        let b = [UInt8](data)
        var i = 0, start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 {
                    var end = i
                    if end > start, b[end - 1] == 0 { end -= 1 }  // 4-byte start code
                    out.append(Data(b[start..<end]))
                }
                i += 3
                start = i
            } else {
                i += 1
            }
        }
        if start >= 0, start < b.count { out.append(Data(b[start...])) }
        return out
    }

    private func nalType(_ n: Data) -> Int {
        guard let f = n.first else { return -1 }
        return codec == .h264 ? Int(f & 0x1f) : Int((f >> 1) & 0x3f)
    }

    private func isParamSet(_ t: Int) -> Bool {
        codec == .h264 ? (t == 7 || t == 8) : (t == 32 || t == 33 || t == 34)
    }

    func handle(_ packet: Data, isConfig: Bool, pts: UInt64) {
        let units = Self.nals(packet)
        let params = units.filter { isParamSet(nalType($0)) }
        if !params.isEmpty, params != paramSets {
            paramSets = params
            makeFormat()
        }
        if isConfig { return }
        let frameUnits = units.filter { !isParamSet(nalType($0)) }
        guard !frameUnits.isEmpty, let format, let session else { return }

        // AVCC/HVCC: 4-byte big-endian length before each NAL.
        var avcc = Data()
        for n in frameUnits { avcc.put32(UInt32(n.count)); avcc.append(n) }

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                  offsetIntoDestination: 0, dataLength: avcc.count) }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }

        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                       flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
            guard status == noErr, let image else { return }
            self?.onFrame?(image, pts.value)
        }
        if status == kVTInvalidSessionErr { makeFormat() }
    }

    private func makeFormat() {
        var fmt: CMFormatDescription?
        let ptrs = paramSets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let sizes = paramSets.map(\.count)
        let constPtrs = ptrs.map { UnsafePointer($0) }
        let status: OSStatus = constPtrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { ss in
                codec == .h264
                    ? CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: pp.count, parameterSetPointers: pp.baseAddress!,
                        parameterSetSizes: ss.baseAddress!, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
                    : CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: pp.count, parameterSetPointers: pp.baseAddress!,
                        parameterSetSizes: ss.baseAddress!, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            }
        }
        guard status == noErr, let fmt else { return }
        format = fmt
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var s: VTDecompressionSession?
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                           decoderSpecification: spec as CFDictionary,
                                           imageBufferAttributes: attrs as CFDictionary,
                                           outputCallback: nil, decompressionSessionOut: &s) == noErr, let s
        else { return }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
    }

    func invalidate() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
    }
}

/// Draws NV12 frames to a CAMetalLayer: Y and CbCr planes become Metal textures
/// straight from the IOSurface (no copy), and a small shader converts to RGB.
final class MetalRenderer {
    let layer = CAMetalLayer()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var clear = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        vertex VOut vmain(uint vid [[vertex_id]]) {
            float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
            float2 t[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
            VOut o; o.pos = float4(p[vid], 0, 1); o.uv = t[vid]; return o;
        }
        fragment float4 fmain(VOut in [[stage_in]],
                              texture2d<float> y [[texture(0)]],
                              texture2d<float> cbcr [[texture(1)]],
                              constant float3x3 &m [[buffer(0)]]) {
            constexpr sampler s(filter::linear);
            float Y = (y.sample(s, in.uv).r - 16.0/255.0) * (255.0/219.0);
            float2 C = (cbcr.sample(s, in.uv).rg - 128.0/255.0) * (255.0/224.0);
            return float4(saturate(m * float3(Y, C.x, C.y)), 1);
        }
        """
        guard let lib = try? device.makeLibrary(source: src, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vmain")
        desc.fragmentFunction = lib.makeFunction(name: "fmain")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipe = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        pipeline = pipe
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)  // phone video is sRGB; tag it so macOS converts for the display
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.presentsWithTransaction = false
    }

    func setClearColor(_ r: Double, _ g: Double, _ b: Double) {
        lock.lock(); clear = MTLClearColor(red: r, green: g, blue: b, alpha: 1); lock.unlock()
    }

    /// Thread-safe; called from the decoder's callback.
    func draw(_ pb: CVPixelBuffer, fitIn viewport: CGRect) {
        guard let cache, CVPixelBufferGetPlaneCount(pb) == 2 else { return }
        func tex(_ plane: Int, _ fmt: MTLPixelFormat) -> MTLTexture? {
            var t: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, fmt,
                                                      CVPixelBufferGetWidthOfPlane(pb, plane),
                                                      CVPixelBufferGetHeightOfPlane(pb, plane), plane, &t)
            return t.flatMap(CVMetalTextureGetTexture)
        }
        guard let y = tex(0, .r8Unorm), let c = tex(1, .rg8Unorm),
              let drawable = layer.nextDrawable(), let cmd = queue.makeCommandBuffer() else { return }

        // BT.601 or BT.709, per the stream.
        let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) as? String
        var m: simd_float3x3 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
            ? simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.344, 1.772), SIMD3(1.402, -0.714, 0)))
            : simd_float3x3(columns: (SIMD3(1, 1, 1), SIMD3(0, -0.187, 1.856), SIMD3(1.575, -0.468, 0)))

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        lock.lock(); pass.colorAttachments[0].clearColor = clear; lock.unlock()
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setViewport(MTLViewport(originX: viewport.minX, originY: viewport.minY,
                                    width: viewport.width, height: viewport.height, znear: 0, zfar: 1))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(y, index: 0)
        enc.setFragmentTexture(c, index: 1)
        enc.setFragmentBytes(&m, length: MemoryLayout<simd_float3x3>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

/// Average colour of a frame's top rows (for the title bar), from the NV12 planes.
func topEdgeColor(_ pb: CVPixelBuffer) -> (Double, Double, Double)? {
    rowColor(pb, rows: [1, 3])?.color
}

/// Average colour of a few rows (16 samples each), plus the brightest sample's luma (0…1),
/// which tells a uniformly black strip from dark content.
func rowColor(_ pb: CVPixelBuffer, rows: [Int]) -> (color: (Double, Double, Double), maxLuma: Double, minLuma: Double)? {
    guard CVPixelBufferGetPlaneCount(pb) == 2 else { return nil }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
          let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let w = CVPixelBufferGetWidthOfPlane(pb, 0)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    let h = CVPixelBufferGetHeightOfPlane(pb, 0)
    var r = 0.0, g = 0.0, b = 0.0, n = 0.0, maxY = 0.0, minY = 1.0
    for row in rows where row >= 0 && row < h {
        for i in 0..<16 {
            let x = (w * (2 * i + 1)) / 32
            let Y = (Double(yBase[row * yStride + x]) - 16) * 255 / 219
            maxY = max(maxY, Y / 255)
            minY = min(minY, Y / 255)
            let cx = (x / 2) * 2
            let Cb = (Double(cBase[(row / 2) * cStride + cx]) - 128) * 255 / 224
            let Cr = (Double(cBase[(row / 2) * cStride + cx + 1]) - 128) * 255 / 224
            r += Y + 1.575 * Cr
            g += Y - 0.187 * Cb - 0.468 * Cr
            b += Y + 1.856 * Cb
            n += 1
        }
    }
    guard n > 0 else { return nil }
    func c(_ v: Double) -> Double { max(0, min(1, v / n / 255)) }
    return ((c(r), c(g), c(b)), maxY, minY)
}
