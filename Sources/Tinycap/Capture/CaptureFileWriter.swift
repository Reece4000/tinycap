import AVFoundation
import ScreenCaptureKit
import TinycapCore

/// Writes a master .mov with sound (AU-3): an H.264 video track plus one AAC track per
/// sound source, all timed on the host clock that ScreenCaptureKit stamps every sample
/// with. Video comes from the recording's stream and sound from a separate audio stream,
/// so sound is the whole system's even when the video is a single window (AU-1).
///
/// Recordings without sound don't use this; they keep `SCRecordingOutput`. iPhone and
/// iPad recordings (DV-3) always do, fed from an AVCaptureSession on the same host clock.
///
/// Sound recordings have no video track; their file starts at the first sound. Their sound
/// is kept lossless, so a WAV is a true copy and an M4A is only compressed once.
final class CaptureFileWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    enum WriterError: LocalizedError {
        case noVideo
        case noSound
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noVideo: return "No video was captured."
            case .noSound: return "No sound was captured."
            case .failed(let reason): return reason
            }
        }
    }

    /// Every sample handler and all writer state run on this queue.
    let queue: DispatchQueue

    private let writer: AVAssetWriter
    /// Nil for a sound recording.
    private let video: AVAssetWriterInput?
    private let audio: [AudioSource: AVAssetWriterInput]
    private var sessionStart: CMTime?
    /// Where each source's sound ends so far in the file.
    private var soundEnd: [AudioSource: CMTime] = [:]
    private var lastTime: CMTime = .zero
    private var lastVideoTime: CMTime?
    private var isFinishing = false

    /// `letterbox` fits frames of another size into width × height instead of
    /// stretching them (a device rotated mid-recording, DV-7). `queue` is the queue the
    /// caller delivers samples on, if it has one.
    convenience init(url: URL, width: Int, height: Int, frameRate: Int, sources: [AudioSource],
                     letterbox: Bool = false, queue: DispatchQueue? = nil) throws {
        // A high bitrate: the master is re-encoded on export, so it only has to be clean.
        let bitrate = Double(width * height * frameRate) * 0.2
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(bitrate, 2_000_000),
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
        if letterbox { videoSettings[AVVideoScalingModeKey] = AVVideoScalingModeResizeAspect }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        video.expectsMediaDataInRealTime = true
        try self.init(url: url, video: video, sources: sources, queue: queue)
    }

    /// A sound recording: `sources` and no video.
    convenience init(url: URL, soundFrom sources: [AudioSource]) throws {
        try self.init(url: url, video: nil, sources: sources, queue: nil)
    }

    private init(url: URL, video: AVAssetWriterInput?, sources: [AudioSource], queue: DispatchQueue?) throws {
        self.queue = queue ?? DispatchQueue(label: "app.tinycap.capture-writer", qos: .userInitiated)
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        self.video = video
        // Sound recordings can run for hours, so one cut off by a crash can still be opened,
        // up to its last few seconds.
        if video == nil { writer.movieFragmentInterval = CMTime(value: 5, timescale: 1) }

        var audio: [AudioSource: AVAssetWriterInput] = [:]
        for source in sources {
            var settings: [String: Any] = [
                AVFormatIDKey: video == nil ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioSource.sampleRate,
                AVNumberOfChannelsKey: source.channelCount,
            ]
            if video == nil {
                settings[AVEncoderBitDepthHintKey] = 16
            } else {
                settings[AVEncoderBitRateKey] = source.bitrate
            }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let name = AVMutableMetadataItem()
            name.identifier = .quickTimeUserDataTrackName
            name.value = source.trackName as NSString
            input.metadata = [name]
            audio[source] = input
        }
        self.audio = audio

        super.init()
        for input in [video].compactMap({ $0 }) + sources.compactMap({ audio[$0] }) {
            guard writer.canAdd(input) else { throw WriterError.failed("Can't write \(input.mediaType.rawValue) to the recording.") }
            writer.add(input)
        }
        guard writer.startWriting() else {
            throw WriterError.failed(writer.error?.localizedDescription ?? "Can't start writing the recording.")
        }
    }

    // MARK: - Samples (on `queue`)

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isFinishing, writer.status == .writing, sample.isValid else { return }
        switch type {
        case .screen: appendScreenFrame(sample)
        case .audio: appendAudio(sample, from: .system)
        case .microphone: appendAudio(sample, from: .microphone)
        @unknown default: break
        }
    }

    private func appendScreenFrame(_ sample: CMSampleBuffer) {
        // ScreenCaptureKit also sends idle and blank frames with no new image; skip them.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete
        else { return }
        appendVideo(sample)
    }

    /// A video frame from an AVCaptureSession, delivered on `queue`.
    func appendCapturedVideo(_ sample: CMSampleBuffer) {
        guard !isFinishing, writer.status == .writing, sample.isValid else { return }
        appendVideo(sample)
    }

    /// A sound buffer from an AVCaptureSession, delivered on `queue`.
    func appendCapturedAudio(_ sample: CMSampleBuffer, source: AudioSource) {
        guard !isFinishing, writer.status == .writing, sample.isValid else { return }
        appendAudio(sample, from: source)
    }

    private func appendVideo(_ sample: CMSampleBuffer) {
        let time = sample.presentationTimeStamp
        // Frames must move forward; one from before a retimed first frame would fail the file.
        if let lastVideoTime, time <= lastVideoTime { return }
        if sessionStart == nil {
            // The file starts at the first frame; sound from before it is dropped.
            writer.startSession(atSourceTime: time)
            sessionStart = time
        }
        guard let video, video.isReadyForMoreMediaData, video.append(sample) else { return }
        lastVideoTime = time
        lastTime = max(lastTime, time)
    }

    private func appendAudio(_ sample: CMSampleBuffer, from source: AudioSource) {
        guard let input = audio[source] else { return }
        let time = sample.presentationTimeStamp
        if video == nil, sessionStart == nil {
            // With no frame to wait for, the file starts at the first sound.
            writer.startSession(atSourceTime: time)
            sessionStart = time
        }
        guard let start = sessionStart else { return }
        guard time >= start, input.isReadyForMoreMediaData else { return }
        // A source whose clock runs fast gets ahead of its times; a skipped buffer brings it back.
        if let end = soundEnd[source], end - time > Self.allowedSlip { return }
        guard fillGap(before: sample, from: source, input: input, start: start), input.append(sample) else { return }
        let end = time + sample.duration
        lastTime = max(lastTime, end.isValid ? end : time)
        if end.isValid { soundEnd[source] = (soundEnd[source] ?? time) + sample.duration }
    }

    /// How far a source may be from its times: too short to hear.
    private static let allowedSlip = CMTime(value: 50, timescale: 1000)

    /// Keeps each source in step with the picture and the other sources. The writer joins a
    /// source's buffers end to end whatever their times say, so where one starts late or
    /// misses some, silence goes in. Later on, differences too short to hear are left until
    /// they add up. False if the writer can't take more yet: `sample` is lost then, and the
    /// next one's gap covers it.
    private func fillGap(before sample: CMSampleBuffer, from source: AudioSource, input: AVAssetWriterInput, start: CMTime) -> Bool {
        let time = sample.presentationTimeStamp
        var end = soundEnd[source] ?? start
        guard time - end > (soundEnd[source] == nil ? .zero : Self.allowedSlip) else { return true }
        while time > end {
            guard input.isReadyForMoreMediaData else { return false }
            guard let silence = sample.silence(at: end, lasting: min(time - end, CMTime(value: 1, timescale: 1))),
                  input.append(silence) else { break }
            end = end + silence.duration
            soundEnd[source] = end
        }
        return input.isReadyForMoreMediaData
    }

    /// Microphone samples from `EchoCancelledMicrophone`, timed on the same host clock.
    func appendMicrophone(_ sample: CMSampleBuffer) {
        // Made on the audio thread and never touched there again, so it can move queues.
        let handoff = SampleHandoff(sample: sample)
        queue.async { [self] in
            guard !isFinishing, writer.status == .writing, handoff.sample.isValid else { return }
            appendAudio(handoff.sample, from: .microphone)
        }
    }

    // MARK: - Finish

    /// Closes the file after the streams have stopped. The last video frame is held
    /// until the last sound, so a still screen at the end doesn't cut the sound short.
    /// `endingAt` holds it until then too: a device sends no frames while its screen is
    /// still, so the file would otherwise end at the last change.
    func finish(endingAt end: CMTime? = nil) async throws {
        let started: Bool = await withCheckedContinuation { done in
            queue.async { [self] in
                isFinishing = true
                if let end, end.isValid { lastTime = max(lastTime, end) }
                guard sessionStart != nil, writer.status == .writing else {
                    if writer.status == .writing { writer.cancelWriting() }
                    done.resume(returning: false)
                    return
                }
                video?.markAsFinished()
                audio.values.forEach { $0.markAsFinished() }
                writer.endSession(atSourceTime: lastTime)
                done.resume(returning: true)
            }
        }
        if writer.status == .failed {
            throw WriterError.failed(writer.error?.localizedDescription ?? "Writing the recording failed.")
        }
        guard started else { throw video == nil ? WriterError.noSound : WriterError.noVideo }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw WriterError.failed(writer.error?.localizedDescription ?? "Writing the recording failed.")
        }
    }

    /// Discards the file (the recording couldn't start).
    func cancel() {
        queue.async { [self] in
            if writer.status == .writing { writer.cancelWriting() }
        }
    }
}

private struct SampleHandoff: @unchecked Sendable {
    let sample: CMSampleBuffer
}

/// Receives the audio stream's screen frames, which nothing uses. Without an output for
/// them ScreenCaptureKit logs an error for every frame.
final class DiscardingStreamOutput: NSObject, SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {}
}
