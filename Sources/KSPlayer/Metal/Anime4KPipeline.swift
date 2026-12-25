import Foundation
import Metal
import simd

public enum Anime4KPreset: Int, CaseIterable, Sendable {
    case off = 0
    case restoreFast = 1
    case upscaleSharpen = 2
    case modeA = 3

    public var displayName: String {
        switch self {
        case .off: return "off"
        case .restoreFast: return "restoreFast"
        case .upscaleSharpen: return "upscaleSharpen"
        case .modeA: return "modeA"
        }
    }
}

struct Anime4KParams {
    var strength: Float
    var darkenStrength: Float
    var clampDelta: Float
    var passMode: Int32
}

/// Pure-Metal post-processing pipeline implementing core Anime4K restore,
/// line-darkening, and adaptive sharpening presets without `glslang` or `libplacebo`.
final class Anime4KPipeline {
    private var pipelines = [String: MTLRenderPipelineState]()
    private var intermediateA: MTLTexture?
    private var intermediateB: MTLTexture?
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastFormat: MTLPixelFormat = .invalid

    private let posBuffer: MTLBuffer?
    private let uvBuffer: MTLBuffer?
    private let indexBuffer: MTLBuffer?
    private let samplerState: MTLSamplerState?

    init() {
        let device = MetalRender.device
        let positions: [simd_float4] = [
            [-1.0, -1.0, 0.0, 1.0],
            [-1.0, 1.0, 0.0, 1.0],
            [1.0, -1.0, 0.0, 1.0],
            [1.0, 1.0, 0.0, 1.0],
        ]
        // Fullscreen offscreen passes keep non-flipped UVs so chained passes stay upright.
        let uvs: [simd_float2] = [
            [0.0, 1.0],
            [0.0, 0.0],
            [1.0, 1.0],
            [1.0, 0.0],
        ]
        let indices: [UInt16] = [0, 1, 2, 3]
        posBuffer = device.makeBuffer(bytes: positions, length: MemoryLayout<simd_float4>.size * positions.count)
        uvBuffer = device.makeBuffer(bytes: uvs, length: MemoryLayout<simd_float2>.size * uvs.count)
        indexBuffer = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt16>.size * indices.count)
        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        samplerState = device.makeSamplerState(descriptor: samplerDesc)
    }

    func prepareIntermediateTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba16Float) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        if lastWidth != width || lastHeight != height || lastFormat != format || intermediateA == nil || intermediateB == nil {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            intermediateA = MetalRender.device.makeTexture(descriptor: desc)
            intermediateB = MetalRender.device.makeTexture(descriptor: desc)
            lastWidth = width
            lastHeight = height
            lastFormat = format
        }
        return intermediateA
    }

    func encode(
        preset: Anime4KPreset,
        source: MTLTexture,
        destination: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        guard preset != .off else { return }
        switch preset {
        case .off:
            return
        case .restoreFast:
            let params = Anime4KParams(strength: 0.72, darkenStrength: 0.14, clampDelta: 0.22, passMode: 0)
            encodePass(fragmentName: "anime4kRestoreFragment", source: source, destination: destination, params: params, commandBuffer: commandBuffer)
        case .upscaleSharpen:
            let params = Anime4KParams(strength: 0.58, darkenStrength: 0.08, clampDelta: 0.18, passMode: 1)
            encodePass(fragmentName: "anime4kUpscaleSharpenFragment", source: source, destination: destination, params: params, commandBuffer: commandBuffer)
        case .modeA:
            guard let mid = intermediateB else {
                let params = Anime4KParams(strength: 0.72, darkenStrength: 0.14, clampDelta: 0.22, passMode: 0)
                encodePass(fragmentName: "anime4kRestoreFragment", source: source, destination: destination, params: params, commandBuffer: commandBuffer)
                return
            }
            let restoreParams = Anime4KParams(strength: 0.80, darkenStrength: 0.16, clampDelta: 0.24, passMode: 0)
            encodePass(fragmentName: "anime4kRestoreFragment", source: source, destination: mid, params: restoreParams, commandBuffer: commandBuffer)
            let sharpenParams = Anime4KParams(strength: 0.55, darkenStrength: 0.06, clampDelta: 0.18, passMode: 1)
            encodePass(fragmentName: "anime4kUpscaleSharpenFragment", source: mid, destination: destination, params: sharpenParams, commandBuffer: commandBuffer)
        }
    }

    private func pipeline(fragmentName: String, format: MTLPixelFormat) -> MTLRenderPipelineState {
        let key = "\(fragmentName)-\(format.rawValue)"
        if let existing = pipelines[key] { return existing }
        let state = MetalRender.makePipelineState(fragmentFunction: fragmentName, isSphere: false, pixelFormat: format)
        pipelines[key] = state
        return state
    }

    private func encodePass(
        fragmentName: String,
        source: MTLTexture,
        destination: MTLTexture,
        params: Anime4KParams,
        commandBuffer: MTLCommandBuffer
    ) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = destination
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor),
              let posBuffer, let uvBuffer, let indexBuffer
        else { return }
        var mutableParams = params
        encoder.pushDebugGroup("Anime4K:\(fragmentName)")
        encoder.setRenderPipelineState(pipeline(fragmentName: fragmentName, format: destination.pixelFormat))
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.setFragmentBytes(&mutableParams, length: MemoryLayout<Anime4KParams>.size, index: 0)
        encoder.setFrontFacing(.clockwise)
        encoder.setVertexBuffer(posBuffer, offset: 0, index: 0)
        encoder.setVertexBuffer(uvBuffer, offset: 0, index: 1)
        encoder.drawIndexedPrimitives(type: .triangleStrip, indexCount: 4, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
        encoder.popDebugGroup()
        encoder.endEncoding()
    }
}
