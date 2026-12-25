import CoreGraphics
import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
#if canImport(libass)
import libass
#endif

/// Result of an incremental `libass` render pass for a playback timestamp.
enum AssRenderResult {
    /// No event or canvas change since the previous frame; reuse cached layer.
    case unchanged
    /// No visible ASS glyphs at the requested timestamp; clear cached layer.
    case empty
    /// Tightly bounded RGBA8 image positioned in canvas coordinates.
    case frame(image: CGImage, origin: CGPoint, canvasSize: CGSize)
}

struct AssOverlayRenderItem {
    let id: ObjectIdentifier
    let result: AssRenderResult
}

/// Thread-safe incremental `libass` renderer backed by CoreText font discovery.
/// Falls back cleanly to a no-op stub when the `libass` module is unavailable.
final class AssRenderer: @unchecked Sendable {
    private let lock = NSLock()
    private var lastCanvasSize: CGSize = .zero
    private var lastHDRScale: Float = 1.0
    private var lastHDRMode = false

    #if canImport(libass)
    private var library: OpaquePointer?
    private var renderer: OpaquePointer?
    private var track: OpaquePointer?

    init(fontFamily: String = "PingFang SC") {
        guard let library = ass_library_init() else { return }
        self.library = library
        ass_set_extract_fonts(library, 1)
        ass_set_message_cb(library, { level, format, args, _ in
            guard level <= 2, let format else { return }
            let message = NSString(format: String(cString: format), arguments: args) as String
            KSLog("[libass] \(message)")
        }, nil)
        guard let renderer = ass_renderer_init(library) else { return }
        self.renderer = renderer
        ass_set_fonts(renderer, nil, fontFamily, Int32(ASS_FONTPROVIDER_AUTODETECT.rawValue), nil, 1)
        self.track = ass_new_track(library)
    }

    deinit {
        lock.lock()
        if let track {
            ass_free_track(track)
            self.track = nil
        }
        if let renderer {
            ass_renderer_done(renderer)
            self.renderer = nil
        }
        if let library {
            ass_library_done(library)
            self.library = nil
        }
        lock.unlock()
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return renderer != nil && track != nil
    }

    func loadHeader(_ header: Data) {
        guard !header.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let track else { return }
        header.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: CChar.self).baseAddress else { return }
            ass_process_codec_private(track, UnsafeMutablePointer(mutating: baseAddress), Int32(header.count))
        }
    }

    func loadHeader(_ string: String) {
        guard let data = string.data(using: .utf8) else { return }
        loadHeader(data)
    }

    func processChunk(_ data: Data, startMS: Int64, durationMS: Int64) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let track else { return }
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: CChar.self).baseAddress else { return }
            ass_process_chunk(track, UnsafeMutablePointer(mutating: baseAddress), Int32(data.count), startMS, max(0, durationMS))
        }
    }

    func processDialogue(_ string: String, startMS: Int64, durationMS: Int64) {
        guard let data = string.data(using: .utf8) else { return }
        processChunk(data, startMS: startMS, durationMS: durationMS)
    }

    func flush() {
        lock.lock()
        defer { lock.unlock() }
        if let track {
            ass_flush_events(track)
        }
        lastCanvasSize = .zero
    }

    func render(at time: TimeInterval, canvasSize: CGSize, hdrMode: Bool = false, hdrNits: Float = 203.0) -> AssRenderResult {
        lock.lock()
        defer { lock.unlock() }
        guard let renderer, let track, canvasSize.width >= 1, canvasSize.height >= 1 else {
            return .empty
        }
        let roundedSize = CGSize(width: ceil(canvasSize.width), height: ceil(canvasSize.height))
        let targetW = Int32(max(1, min(4096, Int(roundedSize.width))))
        let targetH = Int32(max(1, min(4096, Int(roundedSize.height))))
        let clampedNits = max(80.0, min(400.0, hdrNits))
        let canvasChanged = Int32(lastCanvasSize.width) != targetW || Int32(lastCanvasSize.height) != targetH
        let hdrChanged = lastHDRMode != hdrMode || abs(lastHDRScale - clampedNits) > 0.5
        if canvasChanged {
            ass_set_storage_size(renderer, targetW, targetH)
            ass_set_frame_size(renderer, targetW, targetH)
            lastCanvasSize = CGSize(width: Int(targetW), height: Int(targetH))
        }
        lastHDRMode = hdrMode
        lastHDRScale = clampedNits

        var detectChange: Int32 = 0
        let timestampMS = Int64(max(0, time) * 1000.0)
        guard let head = ass_render_frame(renderer, track, timestampMS, &detectChange) else {
            return detectChange == 0 && !canvasChanged && !hdrChanged ? .unchanged : .empty
        }
        if detectChange == 0, !canvasChanged, !hdrChanged {
            return .unchanged
        }

        // Compute tight bounding box across all glyph layers.
        var minX = Int32.max
        var minY = Int32.max
        var maxX = Int32.min
        var maxY = Int32.min
        var cursor: UnsafeMutablePointer<ASS_Image>? = head
        while let current = cursor {
            let img = current.pointee
            if img.w > 0, img.h > 0, img.bitmap != nil {
                minX = min(minX, img.dst_x)
                minY = min(minY, img.dst_y)
                maxX = max(maxX, img.dst_x + img.w)
                maxY = max(maxY, img.dst_y + img.h)
            }
            cursor = img.next
        }
        guard minX < maxX, minY < maxY else {
            return .empty
        }
        let bboxW = Int(maxX - minX)
        let bboxH = Int(maxY - minY)
        guard bboxW > 0, bboxH > 0, bboxW <= 4096, bboxH <= 4096 else {
            return .empty
        }

        let bytesPerRow = bboxW * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * bboxH)
        let pqLut: [UInt8]? = hdrMode ? Self.makeSRGBToPQLut(targetNits: clampedNits) : nil

        cursor = head
        while let current = cursor {
            let img = current.pointee
            defer { cursor = img.next }
            guard img.w > 0, img.h > 0, let bitmap = img.bitmap else { continue }
            let color = img.color
            let baseR = UInt32((color >> 24) & 0xFF)
            let baseG = UInt32((color >> 16) & 0xFF)
            let baseB = UInt32((color >> 8) & 0xFF)
            let srcAlpha = UInt32(255 - (color & 0xFF))
            if srcAlpha == 0 { continue }

            let mappedR: UInt32
            let mappedG: UInt32
            let mappedB: UInt32
            if let pqLut {
                mappedR = UInt32(pqLut[Int(baseR)])
                mappedG = UInt32(pqLut[Int(baseG)])
                mappedB = UInt32(pqLut[Int(baseB)])
            } else {
                mappedR = baseR
                mappedG = baseG
                mappedB = baseB
            }

            let dstOriginX = Int(img.dst_x - minX)
            let dstOriginY = Int(img.dst_y - minY)
            let stride = Int(img.stride)
            for row in 0 ..< Int(img.h) {
                let dstY = dstOriginY + row
                if dstY < 0 || dstY >= bboxH { continue }
                let srcRowOffset = row * stride
                let dstRowOffset = dstY * bytesPerRow
                for col in 0 ..< Int(img.w) {
                    let dstX = dstOriginX + col
                    if dstX < 0 || dstX >= bboxW { continue }
                    let coverage = UInt32(bitmap[srcRowOffset + col])
                    if coverage == 0 { continue }
                    let a = (coverage * srcAlpha + 127) / 255
                    if a == 0 { continue }
                    let invA = 255 - a
                    let offset = dstRowOffset + dstX * 4
                    let sr = (mappedR * a + 127) / 255
                    let sg = (mappedG * a + 127) / 255
                    let sb = (mappedB * a + 127) / 255
                    rgba[offset] = UInt8(min(255, sr + (UInt32(rgba[offset]) * invA + 127) / 255))
                    rgba[offset + 1] = UInt8(min(255, sg + (UInt32(rgba[offset + 1]) * invA + 127) / 255))
                    rgba[offset + 2] = UInt8(min(255, sb + (UInt32(rgba[offset + 2]) * invA + 127) / 255))
                    rgba[offset + 3] = UInt8(min(255, a + (UInt32(rgba[offset + 3]) * invA + 127) / 255))
                }
            }
        }

        let colorSpace: CGColorSpace
        if hdrMode, let pqSpace = CGColorSpace(name: CGColorSpace.itur_2020_PQ) {
            colorSpace = pqSpace
        } else {
            colorSpace = CGColorSpaceCreateDeviceRGB()
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: bboxW,
                  height: bboxH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            return .empty
        }
        return .frame(
            image: cgImage,
            origin: CGPoint(x: Int(minX), y: Int(minY)),
            canvasSize: CGSize(width: Int(targetW), height: Int(targetH))
        )
    }

    private static func makeSRGBToPQLut(targetNits: Float) -> [UInt8] {
        let scale = targetNits / 10000.0
        return (0 ..< 256).map { i in
            let s = Float(i) / 255.0
            let linear = s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            let p = pow(max(0.0, linear * scale), 2610.0 / 16384.0)
            let pq = pow((3424.0 / 4096.0 + 2413.0 / 128.0 * p) / (1.0 + 2392.0 / 128.0 * p), 2523.0 / 32.0)
            return UInt8(max(0, min(255, Int((pq * 255.0).rounded()))))
        }
    }
    #else
    init(fontFamily _: String = "PingFang SC") {}
    var isAvailable: Bool { false }
    func loadHeader(_: Data) {}
    func loadHeader(_: String) {}
    func processChunk(_: Data, startMS _: Int64, durationMS _: Int64) {}
    func processDialogue(_: String, startMS _: Int64, durationMS _: Int64) {}
    func flush() {}
    func render(at _: TimeInterval, canvasSize _: CGSize, hdrMode _: Bool = false, hdrNits _: Float = 203.0) -> AssRenderResult { .empty }
    #endif
}
