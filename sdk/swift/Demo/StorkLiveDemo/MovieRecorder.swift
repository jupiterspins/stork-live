// Writes the pictures the avatar view finishes, and the sound she speaks, into an .mp4 (H.264 + AAC), so that what a phone showed can be
// looked at on another machine. Pictures are stamped by their video-frame time (multiples of 1/25 s); the sound starts where the listener heard it.
import AVFoundation
import CoreGraphics
import CoreVideo

final class MovieRecorder {
    private let writer: AVAssetWriter, video: AVAssetWriterInput, audio: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "ai.stork.livedemo.movie")
    private let size: Int
    private var first: Double? = nil, lastIndex: Int64 = -1
    private(set) var framesWritten = 0, framesDropped = 0
    /// The clock time (CACurrentMediaTime) of the movie's time zero; nil until the first picture.
    var startTime: Double? { queue.sync { first } }

    init(url: URL, size: Int) throws {
        try? FileManager.default.removeItem(at: url)
        self.size = size
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size, AVVideoHeightKey: size,
                                                                       AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000, AVVideoExpectedSourceFrameRateKey: 25]])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size])
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
        audio.expectsMediaDataInRealTime = false
        guard writer.canAdd(video), writer.canAdd(audio) else { throw NSError(domain: "MovieRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot add the tracks"]) }
        writer.add(video); writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "MovieRecorder", code: 2) }
        writer.startSession(atSourceTime: .zero)
    }

    /// One finished picture and the clock time of its video frame.
    func add(_ image: CGImage, at time: Double) {
        queue.async { [self] in
            if first == nil { first = time }
            let index = Int64(((time - first!) * 25).rounded())
            guard index > lastIndex, video.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { framesDropped += 1; return }
            var pb: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { framesDropped += 1; return }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: size, height: size, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            if adaptor.append(buffer, withPresentationTime: CMTime(value: index, timescale: 25)) { framesWritten += 1; lastIndex = index } else { framesDropped += 1 }
        }
    }

    /// Adds the sound (16 kHz mono floats) so that its first sample sits at clock time `heardAt`, then closes the file.
    func finish(pcm: [Float], sampleRate: Double, heardAt: Double, done: @escaping (Error?) -> Void) {
        queue.async { [self] in
            video.markAsFinished()
            let offset = max(0, heardAt - (first ?? heardAt))
            var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                                   mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
            let step = 8000; var o = 0, failed = false
            while o < pcm.count, !failed, let format = format {
                let n = min(step, pcm.count - o)
                let ints = pcm[o..<(o + n)].map { Int16(max(-32768, min(32767, ($0 * 32768).rounded()))) }
                var block: CMBlockBuffer?, sample: CMSampleBuffer?
                CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: n * 2, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                   offsetToData: 0, dataLength: n * 2, flags: 0, blockBufferOut: &block)
                if let block = block {
                    ints.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n * 2) }
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: n,
                                                                         presentationTimeStamp: CMTime(seconds: offset + Double(o) / sampleRate, preferredTimescale: 48000), packetDescriptions: nil, sampleBufferOut: &sample)
                }
                var waited = 0
                while !audio.isReadyForMoreMediaData && waited < 2000 { usleep(1000); waited += 1 }
                if let sample = sample, audio.isReadyForMoreMediaData, audio.append(sample) { o += n } else { failed = true }
            }
            audio.markAsFinished()
            writer.finishWriting { done(failed ? (self.writer.error ?? NSError(domain: "MovieRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "could not write the sound"])) : self.writer.error) }
        }
    }
}
