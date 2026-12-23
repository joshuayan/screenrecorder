import AVFoundation
import CoreMedia
import Foundation

/// 实时双路混音器：将「麦克风」与「系统/应用声音」统一重采样到 48kHz 立体声 Float32 并按时间戳混合输出。
///
/// 所有方法均在录制引擎的 `videoQueue` 上串行调用，无需额外加锁。
final class AudioMixer {

    enum Source: Hashable {
        case mic
        case system
    }

    static let sampleRate: Double = 48_000
    static let channelCount: Int = 2
    static let chunkFrames: Int = 1024
    /// 60ms 混音缓冲窗口：允许麦克风与系统声音以轻微时间差到达并在同一时间槽内相加
    static let latencyFrames: Int64 = 2880
    /// 最多允许向前预留 4 秒缓冲，避免异常时钟跳变导致内存暴涨
    private static let maxLookaheadFrames: Int64 = 48_000 * 4
    /// ±10ms 内视为连续帧，首尾无缝衔接消除微抖动爆音
    private static let stitchToleranceFrames: Int64 = 480

    var micGain: Float
    var systemGain: Float

    private(set) var isStarted = false
    private var sessionStartPTS = CMTime.invalid
    private var bufferStartFrame: Int64 = 0
    /// 交错立体声缓冲（L0, R0, L1, R1, ...）
    private var stereoSamples: [Float] = []
    private var maxWrittenFrame: Int64 = 0
    private var lastEndFrame: [Source: Int64] = [:]

    private let outputFormat: CMAudioFormatDescription?

    init(micGain: Float = 1.0, systemGain: Float = 0.85) {
        self.micGain = micGain
        self.systemGain = systemGain
        self.outputFormat = Self.makeCanonicalFormatDescription()
    }

    // MARK: - 静态工具

    /// 创建混音后的 AAC 编码写入输入（48kHz / 双声道 / 192kbps）。
    static func makeOutputWriterInput() -> AVAssetWriterInput {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: 192_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        return input
    }

    /// 软限幅：0.9 以下保持线性无染色，0.9 以上平滑压缩到 [-1.0, 1.0]，避免双路叠加破音。
    static func softLimit(_ x: Float) -> Float {
        let mag = abs(x)
        if mag <= 0.9 { return x }
        let limited = 0.9 + 0.1 * tanh((mag - 0.9) / 0.1)
        return max(-1.0, min(1.0, copysign(limited, x)))
    }

    private static func makeCanonicalFormatDescription() -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channelCount * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channelCount * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        return status == noErr ? desc : nil
    }

    /// 从任意 PCM `CMSampleBuffer` 提取交错 48kHz 立体声 Float32 采样。
    /// 支持 Float32 / Int16 / Int32，支持交错与非交错（如 SCStream），单声道自动复制到左右声道。
    static func extractStereo48k(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0,
              asbd.mChannelsPerFrame > 0 else {
            return nil
        }

        let numFrames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numFrames > 0 else { return [] }

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, bufferListSize > 0 else { return nil }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }
        let ablPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        let fetchStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard fetchStatus == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let chCount = Int(asbd.mChannelsPerFrame)

        func readSample(buffer: AudioBuffer, index: Int) -> Float {
            guard let data = buffer.mData else { return 0 }
            let byteCount = Int(buffer.mDataByteSize)
            if isFloat && bits == 32 {
                guard (index + 1) * 4 <= byteCount else { return 0 }
                return data.assumingMemoryBound(to: Float.self)[index]
            } else if isSignedInt && bits == 16 {
                guard (index + 1) * 2 <= byteCount else { return 0 }
                return Float(data.assumingMemoryBound(to: Int16.self)[index]) / 32_768.0
            } else if isSignedInt && bits == 32 {
                guard (index + 1) * 4 <= byteCount else { return 0 }
                return Float(data.assumingMemoryBound(to: Int32.self)[index]) / 2_147_483_648.0
            }
            return 0
        }

        var srcStereo = [Float](repeating: 0, count: numFrames * 2)
        if isNonInterleaved {
            guard let leftBuf = buffers.first else { return nil }
            let rightBuf = buffers.count >= 2 ? buffers[1] : leftBuf
            for i in 0..<numFrames {
                srcStereo[i * 2] = readSample(buffer: leftBuf, index: i)
                srcStereo[i * 2 + 1] = readSample(buffer: rightBuf, index: i)
            }
        } else {
            guard let buf = buffers.first else { return nil }
            for i in 0..<numFrames {
                let base = i * chCount
                let l = readSample(buffer: buf, index: base)
                let r = chCount >= 2 ? readSample(buffer: buf, index: base + 1) : l
                srcStereo[i * 2] = l
                srcStereo[i * 2 + 1] = r
            }
        }

        // 若采样率已接近 48kHz 则直接返回，否则线性重采样
        if abs(asbd.mSampleRate - sampleRate) <= 1.0 {
            return srcStereo
        }
        let ratio = sampleRate / asbd.mSampleRate
        let outFrames = max(1, Int(round(Double(numFrames) * ratio)))
        var resampled = [Float](repeating: 0, count: outFrames * 2)
        for i in 0..<outFrames {
            let srcPos = Double(i) / ratio
            let idx0 = min(numFrames - 1, Int(floor(srcPos)))
            let idx1 = min(numFrames - 1, idx0 + 1)
            let frac = Float(srcPos - Double(idx0))
            let l0 = srcStereo[idx0 * 2]
            let l1 = srcStereo[idx1 * 2]
            let r0 = srcStereo[idx0 * 2 + 1]
            let r1 = srcStereo[idx1 * 2 + 1]
            resampled[i * 2] = l0 + (l1 - l0) * frac
            resampled[i * 2 + 1] = r0 + (r1 - r0) * frac
        }
        return resampled
    }

    // MARK: - 混音会话控制

    func start(at pts: CMTime) {
        sessionStartPTS = pts
        bufferStartFrame = 0
        stereoSamples.removeAll(keepingCapacity: true)
        maxWrittenFrame = 0
        lastEndFrame.removeAll()
        isStarted = pts.isValid && !pts.isIndefinite
    }

    func append(
        _ sampleBuffer: CMSampleBuffer,
        source: Source,
        sourceClock: CMClock? = nil,
        targetClock: CMClock? = nil
    ) -> [CMSampleBuffer] {
        guard isStarted, CMSampleBufferIsValid(sampleBuffer) else { return [] }
        var pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && !pts.isIndefinite else { return [] }

        if let sourceClock, let targetClock, sourceClock !== targetClock {
            pts = CMSyncConvertTime(pts, from: sourceClock, to: targetClock)
        }
        guard let stereo = Self.extractStereo48k(from: sampleBuffer), !stereo.isEmpty else {
            return []
        }
        append(interleavedStereo48k: stereo, at: pts, source: source)
        return drainReadyChunks()
    }

    /// 将已转为 48kHz 交错立体声的采样混入时间轴（供生产与自检共用）。
    func append(interleavedStereo48k samples: [Float], at pts: CMTime, source: Source) {
        guard isStarted, pts.isValid, !pts.isIndefinite else { return }
        let frameCount = Int64(samples.count / 2)
        guard frameCount > 0 else { return }

        let gain: Float = (source == .mic) ? micGain : systemGain
        let rawStart = Int64(round((pts.seconds - sessionStartPTS.seconds) * Self.sampleRate))

        let startFrame: Int64
        if let prevEnd = lastEndFrame[source], abs(rawStart - prevEnd) <= Self.stitchToleranceFrames {
            startFrame = prevEnd
        } else {
            startFrame = rawStart
        }

        // 忽略早于当前已排放窗口的数据
        let endFrame = startFrame + frameCount
        guard endFrame > bufferStartFrame else { return }

        // 忽略过远未来的异常时间戳
        guard startFrame - bufferStartFrame <= Self.maxLookaheadFrames else { return }

        let requiredFrames = Int(endFrame - bufferStartFrame)
        let requiredSamples = requiredFrames * Self.channelCount
        if stereoSamples.count < requiredSamples {
            stereoSamples.append(contentsOf: repeatElement(Float(0), count: requiredSamples - stereoSamples.count))
        }

        let copyStartOffset = startFrame < bufferStartFrame ? Int(bufferStartFrame - startFrame) : 0
        for i in copyStartOffset..<Int(frameCount) {
            let dstFrame = Int(startFrame + Int64(i) - bufferStartFrame)
            let dstIdx = dstFrame * 2
            stereoSamples[dstIdx] += samples[i * 2] * gain
            stereoSamples[dstIdx + 1] += samples[i * 2 + 1] * gain
        }

        lastEndFrame[source] = endFrame
        if endFrame > maxWrittenFrame {
            maxWrittenFrame = endFrame
        }
    }

    func drainReadyChunks() -> [CMSampleBuffer] {
        guard isStarted else { return [] }
        var out: [CMSampleBuffer] = []
        while maxWrittenFrame - bufferStartFrame >= Self.latencyFrames + Int64(Self.chunkFrames) {
            if let sb = popChunk(frameCount: Self.chunkFrames) {
                out.append(sb)
            } else {
                break
            }
        }
        return out
    }

    /// 推进到指定时间点（扣除 60ms 混音窗口），确保单路静音或暂停时不会卡住音频输出。
    func drain(upTo currentPTS: CMTime) -> [CMSampleBuffer] {
        guard isStarted, currentPTS.isValid, !currentPTS.isIndefinite else { return [] }
        let targetFrame = Int64(floor((currentPTS.seconds - sessionStartPTS.seconds) * Self.sampleRate))
            - Self.latencyFrames
        guard targetFrame > bufferStartFrame else { return [] }
        var out: [CMSampleBuffer] = []
        while bufferStartFrame + Int64(Self.chunkFrames) <= targetFrame {
            if let sb = popChunk(frameCount: Self.chunkFrames) {
                out.append(sb)
            } else {
                break
            }
        }
        return out
    }

    /// 录制结束时排空所有剩余已混合采样。
    func flushRemaining() -> [CMSampleBuffer] {
        guard isStarted else { return [] }
        var out: [CMSampleBuffer] = []
        while bufferStartFrame < maxWrittenFrame {
            let remaining = Int(min(Int64(Self.chunkFrames), maxWrittenFrame - bufferStartFrame))
            if let sb = popChunk(frameCount: remaining) {
                out.append(sb)
            } else {
                break
            }
        }
        return out
    }

    // MARK: - 内部输出构建

    private func popChunk(frameCount: Int) -> CMSampleBuffer? {
        guard frameCount > 0 else { return nil }
        let neededSamples = frameCount * Self.channelCount
        if stereoSamples.count < neededSamples {
            stereoSamples.append(contentsOf: repeatElement(Float(0), count: neededSamples - stereoSamples.count))
        }

        var chunk = [Float](repeating: 0, count: neededSamples)
        for i in 0..<neededSamples {
            chunk[i] = Self.softLimit(stereoSamples[i])
        }
        stereoSamples.removeFirst(neededSamples)

        let ptsSeconds = sessionStartPTS.seconds + Double(bufferStartFrame) / Self.sampleRate
        let pts = CMTime(seconds: ptsSeconds, preferredTimescale: Int32(Self.sampleRate))
        bufferStartFrame += Int64(frameCount)

        return makeSampleBuffer(interleavedStereo: chunk, pts: pts)
    }

    private func makeSampleBuffer(interleavedStereo: [Float], pts: CMTime) -> CMSampleBuffer? {
        guard let outputFormat else { return nil }
        let frameCount = interleavedStereo.count / Self.channelCount
        let byteLength = interleavedStereo.count * MemoryLayout<Float>.size
        guard frameCount > 0, byteLength > 0, let mem = malloc(byteLength) else { return nil }

        interleavedStereo.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(mem, src, byteLength)
            }
        }

        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: mem,
            blockLength: byteLength,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == noErr, let block = blockBuffer else {
            free(mem)
            return nil
        }
        CMBlockBufferAssureBlockMemory(block)

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: outputFormat,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return sbStatus == noErr ? sampleBuffer : nil
    }
}
