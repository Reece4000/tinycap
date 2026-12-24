// End-to-end check of sound recordings without a screen, a microphone or any permission:
// feeds generated sound to CaptureFileWriter as ScreenCaptureKit would, then exports the
// master with SoundExporter and measures the files. Run via scripts/sound-check.sh.
//
// Each source is silent except for short tones at known times, so where a tone lands in a
// file shows whether the sources stayed in step.
@preconcurrency import AVFoundation
import Foundation
import TinycapCore

@main
struct SoundCheck {
    /// Host time of the first sound: like the real clock, nowhere near zero.
    static let clock = 54_321.987
    static let tones: [AudioSource: [Double]] = [.system: [1, 3], .microphone: [2, 3]]
    static let toneLength = 0.2

    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())
            .appendingPathComponent("work", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)

        var failures = 0
        func check(_ ok: Bool, _ message: String) {
            print((ok ? "  ok   " : "  FAIL ") + message)
            if !ok { failures += 1 }
        }
        /// Tones start where they should, within 5 ms.
        func checkTones(_ found: [Double], _ expected: [Double], _ name: String) {
            let close = found.count == expected.count && zip(found, expected).allSatisfy { abs($0 - $1) < 0.005 }
            check(close, "\(name): tones at \(found.map { String(format: "%.3f", $0) }) s, expected \(expected)")
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            // The file starts at the first sound, whichever source it comes from.
            print("two sources, system audio starts 0.3 s after the microphone")
            let master = dir.appendingPathComponent("master.mov")
            try await record(to: master, [Feed(.microphone, from: 0, to: 5), Feed(.system, from: 0.3, to: 5)])
            let info = try await MasterInfo.load(master)
            check(info.isSoundOnly, "no video track")
            check(info.audioTracks.map(\.source) == [.system, .microphone], "tracks \(info.audioTracks.map(\.source.rawValue))")
            check(abs(info.duration - 5) < 0.03, "lasts \(String(format: "%.3f", info.duration)) s, expected 5")
            for track in info.audioTracks {
                checkTones(try await toneStarts(in: master, track: track.trackID), tones[track.source]!, "\(track.source.rawValue)")
            }

            print("the microphone's first buffer arrives late, and is from before the file starts")
            let late = dir.appendingPathComponent("late.mov")
            try await record(to: late, [Feed(.system, from: 0, to: 4), Feed(.microphone, from: -0.05, to: 4, arrivesLate: 0.1)])
            for track in try await MasterInfo.load(late).audioTracks {
                checkTones(try await toneStarts(in: late, track: track.trackID), tones[track.source]!, "\(track.source.rawValue)")
            }

            print("the microphone drops out for half a second")
            let gap = dir.appendingPathComponent("gap.mov")
            try await record(to: gap, [Feed(.system, from: 0, to: 4), Feed(.microphone, from: 0, to: 1.4), Feed(.microphone, from: 1.9, to: 4)])
            for track in try await MasterInfo.load(gap).audioTracks {
                checkTones(try await toneStarts(in: gap, track: track.trackID), tones[track.source]!, "\(track.source.rawValue)")
            }

            print("one source")
            let single = dir.appendingPathComponent("single.mov")
            try await record(to: single, [Feed(.microphone, from: 0, to: 4)])
            let singleInfo = try await MasterInfo.load(single)
            check(singleInfo.isSoundOnly && singleInfo.audioTracks.map(\.source) == [.microphone], "only a microphone track")

            print("no sound")
            do {
                try await CaptureFileWriter(url: dir.appendingPathComponent("empty.mov"), soundFrom: [.system, .microphone]).finish()
                check(false, "finishing without any sound threw nothing")
            } catch {
                check(error.localizedDescription == "No sound was captured.", "error: \(error.localizedDescription)")
            }

            print("a source that never delivers doesn't stop the other")
            let half = dir.appendingPathComponent("half.mov")
            try await record(to: half, [Feed(.system, from: 0, to: 20)], sources: [.system, .microphone])
            let halfInfo = try await MasterInfo.load(half)
            check(abs(halfInfo.duration - 20) < 0.03, "lasts \(String(format: "%.3f", halfInfo.duration)) s, expected 20")
            let halfOut = dir.appendingPathComponent("half.m4a")
            try await export(half, halfInfo, .m4a, to: halfOut)
            checkTones(try await toneStarts(in: halfOut), [1, 3], "exported mix")

            print("cut off by a crash")
            let running = dir.appendingPathComponent("running.mov")
            let writer = try CaptureFileWriter(url: running, soundFrom: [.system, .microphone])
            await feed(writer, [Feed(.system, from: 0, to: 14), Feed(.microphone, from: 0, to: 14)])
            try await Task.sleep(for: .milliseconds(300))
            let crashed = dir.appendingPathComponent("crashed.mov")
            try FileManager.default.copyItem(at: running, to: crashed) // what a crash now would leave
            writer.cancel()
            if let saved = try? await MasterInfo.load(crashed) {
                check(saved.isSoundOnly && saved.duration >= 8, "opens, with \(String(format: "%.1f", saved.duration)) of 14 s")
                for track in saved.audioTracks {
                    checkTones(try await toneStarts(in: crashed, track: track.trackID), tones[track.source]!, "\(track.source.rawValue)")
                }
            } else {
                check(false, "can't be opened")
            }

            struct Case {
                let name: String, format: ExportFormat, keep: [AudioSource]
                var separate = false
                var trim: (Double, Double)?
                /// Tones per track, and channels per track.
                let tones: [[Double]], channels: [UInt32]
            }
            let cases = [
                Case(name: "m4a mixed", format: .m4a, keep: [.system, .microphone], tones: [[1, 2, 3]], channels: [2]),
                Case(name: "m4a mixed, trimmed", format: .m4a, keep: [.system, .microphone], trim: (1.5, 4.25), tones: [[0.5, 1.5]], channels: [2]),
                Case(name: "m4a separate", format: .m4a, keep: [.system, .microphone], separate: true, tones: [[1, 3], [2, 3]], channels: [2, 1]),
                Case(name: "m4a separate, trimmed", format: .m4a, keep: [.system, .microphone], separate: true, trim: (1.5, 4.25), tones: [[1.5], [0.5, 1.5]], channels: [2, 1]),
                Case(name: "m4a microphone, trimmed", format: .m4a, keep: [.microphone], trim: (1.5, 4.25), tones: [[0.5, 1.5]], channels: [1]),
                Case(name: "wav mixed", format: .wav, keep: [.system, .microphone], tones: [[1, 2, 3]], channels: [2]),
                Case(name: "wav, separate tracks asked for", format: .wav, keep: [.system, .microphone], separate: true, trim: (1.5, 4.25), tones: [[0.5, 1.5]], channels: [2]),
                Case(name: "wav system audio, which starts late", format: .wav, keep: [.system], tones: [[1, 3]], channels: [2]),
                Case(name: "wav microphone", format: .wav, keep: [.microphone], tones: [[2, 3]], channels: [1]),
            ]
            for (i, c) in cases.enumerated() {
                print(c.name)
                let out = dir.appendingPathComponent("export\(i)").appendingPathExtension(c.format.fileExtension)
                try await export(master, info, c.format, keep: c.keep, separate: c.separate, trim: c.trim, to: out)
                let asset = AVURLAsset(url: out)
                let expected = c.trim.map { $0.1 - $0.0 } ?? info.duration
                let duration = try await asset.load(.duration).seconds
                check(abs(duration - expected) < 0.03, "lasts \(String(format: "%.3f", duration)) s, expected \(String(format: "%.3f", expected))")
                check(try await asset.loadTracks(withMediaType: .video).isEmpty, "no video track")
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                var channels: [UInt32] = []
                for track in tracks {
                    let format = try await track.load(.formatDescriptions).first!
                    channels.append(CMAudioFormatDescriptionGetStreamBasicDescription(format)!.pointee.mChannelsPerFrame)
                }
                check(channels == c.channels, "channels per track \(channels), expected \(c.channels)")
                if c.separate, c.format == .m4a {
                    check(try await MasterInfo.audioTracks(of: asset).map(\.source) == c.keep, "tracks keep their names")
                }
                for (track, expected) in zip(tracks, c.tones) {
                    checkTones(try await toneStarts(in: out, track: track.trackID), expected, "track \(track.trackID)")
                }
                let options = options(info, c.format, keep: c.keep, separate: c.separate, trim: nil)
                let estimate = try await SoundExporter(format: c.format).estimateSize(
                    master: master, options: options, start: c.trim?.0 ?? 0, end: c.trim?.1 ?? info.duration)
                let bytes = (try out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                check((0.5...1.5).contains(Double(estimate) / Double(bytes)), "estimate \(ByteSize.format(estimate)), file \(ByteSize.format(Int64(bytes)))")
            }

            print("nothing kept")
            do {
                try await export(master, info, .m4a, keep: [], to: dir.appendingPathComponent("nothing.m4a"))
                check(false, "exporting with every source off threw nothing")
            } catch {
                check(error.localizedDescription == "The recording has no sound.", "error: \(error.localizedDescription)")
            }

            print("cancel")
            let cancelled = dir.appendingPathComponent("cancelled.m4a")
            let task = Task { try await export(half, halfInfo, .m4a, to: cancelled) }
            task.cancel()
            if case .failure(let error) = await task.result {
                check(error is CancellationError, "throws CancellationError (\(type(of: error)))")
            } else {
                check(false, "cancel threw nothing")
            }
            check(!FileManager.default.fileExists(atPath: cancelled.path), "no partial file after cancel")
        } catch {
            print("ERROR \(error)")
            failures += 1
        }
        print(failures == 0 ? "PASS" : "FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - Exporting

    static func options(_ info: MasterInfo, _ format: ExportFormat, keep: [AudioSource], separate: Bool,
                        trim: (Double, Double)?) -> ExportOptions {
        ExportOptions(timeRange: trim.map { CMTimeRange(seconds: $0.0, $0.1) }, format: .sound(format),
                      audioTrackIDs: info.audioTracks.filter { keep.contains($0.source) }.map(\.trackID),
                      separateAudioTracks: separate)
    }

    static func export(_ master: URL, _ info: MasterInfo, _ format: ExportFormat, keep: [AudioSource] = [.system, .microphone],
                       separate: Bool = false, trim: (Double, Double)? = nil, to url: URL) async throws {
        try await Exporters.exporter(for: format).export(
            master: master, options: options(info, format, keep: keep, separate: separate, trim: trim), to: url) { _ in }
    }

    // MARK: - Recording generated sound

    /// One source's buffers from `start` to `end`, in seconds after the clock's start.
    struct Feed {
        let source: AudioSource, start: Double, end: Double, arrivesLate: Double
        init(_ source: AudioSource, from start: Double, to end: Double, arrivesLate: Double = 0) {
            (self.source, self.start, self.end, self.arrivesLate) = (source, start, end, arrivesLate)
        }
    }

    static func record(to url: URL, _ feeds: [Feed], sources: [AudioSource]? = nil) async throws {
        let recorded = AudioSource.allCases.filter { source in feeds.contains { $0.source == source } }
        let writer = try CaptureFileWriter(url: url, soundFrom: sources ?? recorded)
        await feed(writer, feeds)
        try await writer.finish()
    }

    /// Hands the writer every buffer in the order it would arrive, faster than real time.
    /// The microphone runs at another rate and buffer size, as real ones do.
    static func feed(_ writer: CaptureFileWriter, _ feeds: [Feed]) async {
        var buffers: [(arrival: Double, source: AudioSource, sample: CMSampleBuffer)] = []
        for feed in feeds {
            let rate = feed.source == .system ? 48_000.0 : 44_100.0
            let size = feed.source == .system ? 960 : 2048
            var frame = Int((feed.start * rate).rounded())
            let last = Int((feed.end * rate).rounded())
            while frame < last {
                let count = min(size, last - frame)
                let arrival = Double(frame + count) / rate + feed.arrivesLate
                buffers.append((arrival, feed.source, sound(feed.source, rate: rate, from: frame, count: count)))
                frame += count
            }
        }
        buffers.sort { $0.arrival < $1.arrival }
        for (i, buffer) in buffers.enumerated() {
            nonisolated(unsafe) let sample = buffer.sample
            writer.queue.sync { writer.appendCapturedAudio(sample, source: buffer.source) }
            if i % 4 == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        }
    }

    static func sound(_ source: AudioSource, rate: Double, from first: Int, count: Int) -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(source.channelCount))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            let t = Double(first + i) / rate
            let on = tones[source]!.contains { t >= $0 && t < $0 + toneLength }
            // A little noise between tones, so files are about the size real sound makes them.
            let value = on ? Float(cos(2 * .pi * 1000 * t) * 0.4) : Float.random(in: -0.03...0.03)
            for channel in 0..<source.channelCount { buffer.floatChannelData![channel][i] = value }
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
            presentationTimeStamp: CMTime(seconds: clock + Double(first) / rate, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: count, sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                       flags: 0, bufferList: buffer.audioBufferList)
        return sample!
    }

    // MARK: - Measuring

    /// When each tone starts in a file's sound track (the first one if not given), in seconds.
    static func toneStarts(in url: URL, track id: CMPersistentTrackID? = nil) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first { id == nil || $0.trackID == id }!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.startReading()
        var starts: [Double] = [], lastLoud = -1.0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = sample.dataBuffer else { continue }
            var samples = [Float](repeating: 0, count: block.dataLength / 4)
            _ = samples.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: block.dataLength, destination: $0.baseAddress!) }
            let time = sample.presentationTimeStamp.seconds
            for (i, value) in samples.enumerated() where abs(value) > 0.15 {
                let t = time + Double(i) / 48_000
                if t - lastLoud > 0.1 { starts.append(t) }
                lastLoud = t
            }
        }
        return starts
    }
}
