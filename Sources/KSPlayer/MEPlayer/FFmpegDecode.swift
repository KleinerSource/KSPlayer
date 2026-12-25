//
//  FFmpegDecode.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import AVFoundation
import Foundation
import Libavcodec

class FFmpegDecode: DecodeProtocol {
    private let options: KSOptions
    private var coreFrame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var initializationError: Error?
    private var bestEffortTimestamp = Int64(0)
    private let frameChange: FrameChange
    private let filter: MEFilter
    private let seekByBytes: Bool
    /// 连续因 VideoToolbox 会话失效而容忍的解码错误次数；成功出帧即清零。
    private var hardwareSessionResets = 0
    /// 连续跳过的损坏音频包计数（如 seek 后的截断包）；成功出帧或 seek 后清零。
    private var audioInvalidDataCount = 0
    /// FFmpeg 每次失败只标记重建，后续非关键帧在新会话上可能仍缺参考帧；
    /// 留出几包余量等到下一个可解码的帧，超过后仍按真实故障上报。
    static let maxHardwareSessionResets = 8
    /// 音频流瞬态损坏包的连续容错上限，避免单个坏包直接中断整场播放。
    static let maxConsecutiveAudioInvalidData = 16

    static func shouldSkipInvalidAudioPacket(
        mediaType: AVFoundation.AVMediaType,
        result: Int32,
        consecutiveCount: Int
    ) -> Bool {
        mediaType == .audio && result == AVError.invalidData.code && consecutiveCount < maxConsecutiveAudioInvalidData
    }

    static func isVideoToolboxContext(_ context: UnsafeMutablePointer<AVCodecContext>) -> Bool {
        context.pointee.hw_device_ctx != nil || context.pointee.pix_fmt == AV_PIX_FMT_VIDEOTOOLBOX
    }

    required init(assetTrack: FFmpegAssetTrack, options: KSOptions) {
        self.options = options
        seekByBytes = assetTrack.seekByBytes
        do {
            codecContext = try assetTrack.createContext(options: options)
        } catch {
            initializationError = error
            KSLog(error as CustomStringConvertible)
        }
        codecContext?.pointee.time_base = assetTrack.timebase.rational
        filter = MEFilter(timebase: assetTrack.timebase, isAudio: assetTrack.mediaType == .audio, nominalFrameRate: assetTrack.nominalFrameRate, options: options)
        if assetTrack.mediaType == .video {
            frameChange = VideoSwresample(fps: assetTrack.nominalFrameRate, isDovi: assetTrack.dovi != nil)
        } else {
            frameChange = AudioSwresample(audioDescriptor: assetTrack.audioDescriptor!)
        }
    }

    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        guard let codecContext else {
            completionHandler(.failure(initializationError ?? NSError(errorCode: .codecContextCreate)))
            return
        }
        let sendResult = avcodec_send_packet(codecContext, packet.corePacket)
        updateDecoder(assetTrack: packet.assetTrack, context: codecContext)
        var retryPacket = sendResult == AVError.tryAgain.code
        if sendResult < 0, !retryPacket, sendResult != AVError.eof.code {
            if packet.assetTrack.mediaType == .video, sendResult == AVError.invalidData.code {
                KSLog("Skipping invalid video packet: \(AVError.invalidData)")
                return
            }
            if tolerateAudioInvalidData(result: sendResult, packet: packet) {
                return
            }
            // send_packet 会立即解码已缓冲的帧，会话失效的错误也可能在这里返回。
            if tolerateHardwareSessionReset(result: sendResult, packet: packet, context: codecContext) {
                return
            }
            completionHandler(.failure(NSError(errorCode: packet.assetTrack.mediaType == .audio ? .codecAudioReceiveFrame : .codecVideoReceiveFrame, avErrorCode: sendResult)))
            return
        }

        var receivedFrame = false
        while true {
            let result = avcodec_receive_frame(codecContext, coreFrame)
            // Format negotiation can first happen inside receive_frame. Record
            // the selected backend even when that first hardware frame fails.
            updateDecoder(assetTrack: packet.assetTrack, context: codecContext)
            if result == 0, let inputFrame = coreFrame {
                receivedFrame = true
                hardwareSessionResets = 0
                if packet.assetTrack.mediaType == .audio {
                    audioInvalidDataCount = 0
                }
                if packet.assetTrack.mediaType == .video {
                    if inputFrame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                        packet.assetTrack.actualDecoder = "VideoToolbox (FFmpeg)"
                    } else if let name = codecContext.pointee.codec?.pointee.name {
                        packet.assetTrack.actualDecoder = String(cString: name)
                    }
                }
                let profile = packet.assetTrack.dovi.map { Int($0.dv_profile) }
                let inputMetadata = packet.assetTrack.mediaType == .video ? VideoDisplayMetadata(frame: inputFrame, profile: profile) : nil
                let inputPTS = inputFrame.pointee.pts

                // filter之后，side_data信息会丢失，所以放在这里
                if inputFrame.pointee.nb_side_data > 0 {
                    for i in 0 ..< inputFrame.pointee.nb_side_data {
                        if let sideData = inputFrame.pointee.side_data[Int(i)]?.pointee {
                            if sideData.type == AV_FRAME_DATA_A53_CC {
                                if packet.assetTrack.mediaType == .video, packet.assetTrack.closedCaptionsTrack == nil {
                                    var codecpar = AVCodecParameters()
                                    codecpar.codec_type = AVMEDIA_TYPE_SUBTITLE
                                    codecpar.codec_id = AV_CODEC_ID_EIA_608
                                    if let subtitleAssetTrack = FFmpegAssetTrack(codecpar: codecpar) {
                                        subtitleAssetTrack.name = "Closed Captions"
                                        subtitleAssetTrack.startTime = packet.assetTrack.startTime
                                        subtitleAssetTrack.timebase = packet.assetTrack.timebase
                                        let subtitle = SyncPlayerItemTrack<SubtitleFrame>(mediaType: .subtitle, frameCapacity: 255, options: options)
                                        subtitleAssetTrack.subtitle = subtitle
                                        packet.assetTrack.closedCaptionsTrack = subtitleAssetTrack
                                        subtitle.decode()
                                    }
                                }
                                if let closedCaptionsTrack = packet.assetTrack.closedCaptionsTrack,
                                   let subtitle = closedCaptionsTrack.subtitle
                                {
                                    let closedCaptionsPacket = Packet()
                                    if let corePacket = packet.corePacket {
                                        closedCaptionsPacket.corePacket?.pointee.pts = corePacket.pointee.pts
                                        closedCaptionsPacket.corePacket?.pointee.dts = corePacket.pointee.dts
                                        closedCaptionsPacket.corePacket?.pointee.pos = corePacket.pointee.pos
                                        closedCaptionsPacket.corePacket?.pointee.time_base = corePacket.pointee.time_base
                                        closedCaptionsPacket.corePacket?.pointee.stream_index = corePacket.pointee.stream_index
                                    }
                                    closedCaptionsPacket.corePacket?.pointee.flags |= AV_PKT_FLAG_KEY
                                    closedCaptionsPacket.corePacket?.pointee.size = Int32(sideData.size)
                                    let buffer = av_buffer_ref(sideData.buf)
                                    closedCaptionsPacket.corePacket?.pointee.data = buffer?.pointee.data
                                    closedCaptionsPacket.corePacket?.pointee.buf = buffer
                                    closedCaptionsPacket.assetTrack = closedCaptionsTrack
                                    subtitle.putPacket(packet: closedCaptionsPacket)
                                }
                            } else if sideData.type == AV_FRAME_DATA_SEI_UNREGISTERED {
                                let size = sideData.size
                                if size > AV_UUID_LEN {
                                    let str = String(cString: sideData.data.advanced(by: Int(AV_UUID_LEN)))
                                    options.sei(string: str)
                                }
                            }
                        }
                    }
                }

                filter.filter(options: options, inputFrame: inputFrame) { avframe in
                    do {
                        var frame = try frameChange.change(avframe: avframe)
                        if let videoFrame = frame as? VideoVTBFrame, let pixelBuffer = videoFrame.corePixelBuffer {
                            // Use the filter's output AVFrame, not the most recent
                            // input frame: buffering filters may return older PTS.
                            let metadata = (avframe.pointee.pts == inputPTS ? inputMetadata : nil) ?? VideoDisplayMetadata(frame: avframe, profile: profile)
                            videoFrame.doviMetadata = metadata.dovi
                            videoFrame.doviProfile = profile ?? metadata.dovi?.profile
                            videoFrame.rpuData = metadata.rpu
                            videoFrame.edrMetaData = metadata.edr
                            videoFrame.contentPeakNits = metadata.peakNits
                            if videoFrame.doviProfile == 5, metadata.dovi == nil {
                                throw NSError(errorCode: .codecVideoReceiveFrame, userInfo: [NSLocalizedDescriptionKey: "Dolby Vision Profile 5 frame has no usable RPU metadata"])
                            }
                            pixelBuffer.yCbCrMatrix = avframe.pointee.colorspace.ycbcrMatrix ?? packet.assetTrack.codecpar.color_space.ycbcrMatrix
                            pixelBuffer.colorPrimaries = avframe.pointee.color_primaries.colorPrimaries ?? packet.assetTrack.codecpar.color_primaries.colorPrimaries
                            pixelBuffer.transferFunction = avframe.pointee.color_trc.transferFunction ?? packet.assetTrack.codecpar.color_trc.transferFunction
                            pixelBuffer.colorspace = KSOptions.colorSpace(ycbcrMatrix: pixelBuffer.yCbCrMatrix, transferFunction: pixelBuffer.transferFunction)
                            if let cv = pixelBuffer.cvPixelBuffer {
                                let fullRange = avframe.pointee.color_range == AVCOL_RANGE_JPEG ||
                                    (avframe.pointee.color_range == AVCOL_RANGE_UNSPECIFIED && packet.assetTrack.codecpar.color_range == AVCOL_RANGE_JPEG)
                                CVBufferSetAttachment(cv, kCMFormatDescriptionExtension_FullRangeVideo, NSNumber(value: fullRange), .shouldPropagate)
                                if var displayData = metadata.edr.displayData {
                                    let data = Data(bytes: &displayData, count: MemoryLayout<MasteringDisplayMetadata>.size)
                                    CVBufferSetAttachment(cv, kCVImageBufferMasteringDisplayColorVolumeKey, data as CFData, .shouldPropagate)
                                } else { CVBufferRemoveAttachment(cv, kCVImageBufferMasteringDisplayColorVolumeKey) }
                                if var contentData = metadata.edr.contentData {
                                    let data = Data(bytes: &contentData, count: MemoryLayout<ContentLightMetadata>.size)
                                    CVBufferSetAttachment(cv, kCVImageBufferContentLightLevelInfoKey, data as CFData, .shouldPropagate)
                                } else { CVBufferRemoveAttachment(cv, kCVImageBufferContentLightLevelInfoKey) }
                            }
                            if let pixelBuffer = pixelBuffer as? PixelBuffer {
                                pixelBuffer.formatDescription = packet.assetTrack.formatDescription
                            }
                        }
                        frame.timebase = filter.timebase
                        // frame.timebase = Timebase(avframe.pointee.time_base)
                        frame.size = packet.size
                        frame.position = packet.position
                        frame.duration = avframe.pointee.duration
                        if frame.duration == 0, avframe.pointee.sample_rate != 0, frame.timebase.num != 0 {
                            frame.duration = Int64(avframe.pointee.nb_samples) * Int64(frame.timebase.den) / (Int64(avframe.pointee.sample_rate) * Int64(frame.timebase.num))
                        }
                        var timestamp = avframe.pointee.best_effort_timestamp
                        if timestamp < 0 {
                            timestamp = avframe.pointee.pts
                        }
                        if timestamp < 0 {
                            timestamp = avframe.pointee.pkt_dts
                        }
                        if timestamp < 0 {
                            timestamp = bestEffortTimestamp
                        }
                        frame.timestamp = timestamp
                        bestEffortTimestamp = timestamp &+ frame.duration
                        completionHandler(.success(frame))
                    } catch {
                        completionHandler(.failure(error))
                    }
                }
            } else {
                if result == AVError.eof.code {
                    avcodec_flush_buffers(codecContext)
                    break
                } else if result == AVError.tryAgain.code {
                    if retryPacket {
                        retryPacket = false
                        let retryResult = avcodec_send_packet(codecContext, packet.corePacket)
                        updateDecoder(assetTrack: packet.assetTrack, context: codecContext)
                        if retryResult == 0 { continue }
                        if retryResult != AVError.tryAgain.code, retryResult != AVError.eof.code,
                           !(packet.assetTrack.mediaType == .video && retryResult == AVError.invalidData.code),
                           !tolerateAudioInvalidData(result: retryResult, packet: packet)
                        {
                            completionHandler(.failure(NSError(errorCode: packet.assetTrack.mediaType == .audio ? .codecAudioReceiveFrame : .codecVideoReceiveFrame, avErrorCode: retryResult)))
                        }
                    }
                    break
                } else {
                    // 与 SenPlayer 一致：本次已经收过有效帧时保留输出，下一包
                    // 再判断是否持续失败，不用随后一次收帧错误抹掉本次成功。
                    if receivedFrame { break }
                    let error = NSError(errorCode: packet.assetTrack.mediaType == .audio ? .codecAudioReceiveFrame : .codecVideoReceiveFrame, avErrorCode: result)
                    KSLog(error)
                    // seek 后参考帧尚未齐全或单个压缩包损坏时，继续等待后续视频包。
                    // 只跳过 INVALIDDATA；设备、内存及其他解码故障仍交给会话恢复。
                    if packet.assetTrack.mediaType == .video, result == AVError.invalidData.code {
                        break
                    }
                    if tolerateAudioInvalidData(result: result, packet: packet) {
                        break
                    }
                    if tolerateHardwareSessionReset(result: result, packet: packet, context: codecContext) {
                        break
                    }
                    completionHandler(.failure(error))
                    break
                }
            }
        }
    }

    /// 应用进入后台时 iOS 会使 VideoToolbox 会话失效（kVTInvalidSessionErr）。
    /// FFmpeg 的 videotoolbox hwaccel 对此返回 AVERROR_UNKNOWN 并标记
    /// reconfig_needed，在下一帧重建会话。把这一次错误当作终态，会让返回
    /// 前台后的续播在一帧后停止；容忍连续若干次，之后仍交给会话恢复。
    private func tolerateHardwareSessionReset(
        result: Int32,
        packet: Packet,
        context: UnsafeMutablePointer<AVCodecContext>
    ) -> Bool {
        // 解码失败返回 AVERROR_UNKNOWN；失败帧随后在后处理阶段以
        // AVERROR_EXTERNAL（No frame decoded）返回，两者都属于同一次会话失效。
        guard packet.assetTrack.mediaType == .video,
              result == AVError.unknown.code || result == AVError.external.code,
              Self.isVideoToolboxContext(context),
              hardwareSessionResets < Self.maxHardwareSessionResets
        else { return false }
        hardwareSessionResets += 1
        KSLog("VideoToolbox session reset after decode error, retrying on next packet (\(hardwareSessionResets))")
        return true
    }

    private func tolerateAudioInvalidData(result: Int32, packet: Packet) -> Bool {
        guard Self.shouldSkipInvalidAudioPacket(
            mediaType: packet.assetTrack.mediaType,
            result: result,
            consecutiveCount: audioInvalidDataCount
        ) else { return false }
        audioInvalidDataCount += 1
        KSLog("Skipping invalid audio packet (\(audioInvalidDataCount)): \(AVError.invalidData)")
        return true
    }

    private func updateDecoder(assetTrack: FFmpegAssetTrack, context: UnsafeMutablePointer<AVCodecContext>) {
        guard assetTrack.mediaType == .video else { return }
        if context.pointee.pix_fmt == AV_PIX_FMT_VIDEOTOOLBOX || context.pointee.hw_device_ctx != nil {
            // This fork only installs a VideoToolbox hardware-device context.
            // Do not infer hardware use from the user's preference: negotiation
            // may select a software format, or fail before producing any frame.
            assetTrack.actualDecoder = "VideoToolbox (FFmpeg)"
        } else if let name = context.pointee.codec?.pointee.name {
            assetTrack.actualDecoder = String(cString: name)
        }
    }

    func doFlushCodec() {
        bestEffortTimestamp = Int64(0)
        hardwareSessionResets = 0
        audioInvalidDataCount = 0
        // seek之后要清空下，不然解码可能还会有缓存，导致返回的数据是之前seek的。
        avcodec_flush_buffers(codecContext)
    }

    func shutdown() {
        av_frame_free(&coreFrame)
        avcodec_free_context(&codecContext)
        frameChange.shutdown()
    }

    func decode() {
        bestEffortTimestamp = Int64(0)
        audioInvalidDataCount = 0
        if codecContext != nil {
            avcodec_flush_buffers(codecContext)
        }
    }
}
