// End-to-end check that sound stays in step with the picture, without a screen, a microphone
// or any permission: feeds generated video and sound to CaptureFileWriter as ScreenCaptureKit
// or a device would, and measures the master and its MP4 exports. Run via
// scripts/video-sound-check.sh.
//
// The picture is black and flashes white at known times. Each flash has a tone from one
// source starting with it, so the time between the two is how far that source is out of step.
@preconcurrency import AVFoundation
import Foundation
import TinycapCore

/// One source's buffers from `start` to `end`, in seconds after the first video frame.
struct Feed: Sendable {
    let source: AudioSource, start: Double, end: Double
    /// How fast the source's own clock runs: 1.0002 gives 200 samples too many per million.
    var speed = 1.0
}

struct Scenario: Sendable {
    let name: String, length: Double, feeds: [Feed]
    var fps = 10.0
    /// How many times faster than real time it's fed, slow enough for nothing to be lost.
    var pace = 5.0
    /// Seconds between flashes. The sources take turns to sound with them.
    var spacing = 1.0
    /// Frames only where the picture changes, as an iPhone or iPad sends them.
    var stillScreen = false
    /// Buffers arriving in this time are handed over at once, more than the writer can take.
    var burst: ClosedRange<Double>?
    /// Furthest a tone may be from its flash, in seconds.
    var tolerance = 0.005

    var sources: [AudioSource] { AudioSource.allCases.filter { s in feeds.contains { $0.source == s } } }
    var flashes: [Double] { Array(stride(from: spacing, to: length - 0.5, by: spacing)) }
    func flashes(of source: AudioSource) -> [Double] {
        flashes.enumerated().filter { sources[$0.offset % sources.count] == source }.map(\.element)
    }
}

@main
struct VideoSoundCheck {
    /// Host time of the first frame: like the real clock, nowhere near zero.
    static let clock = 54_321.987
    static let toneLength = 0.2

    /// Ten minutes of microphone, missing 0.2 s in the middle of every minute.
    static let dropsEveryMinute: [Feed] = (0...10).map { (i: Int) -> Feed in
        let drop = Double(i) * 60 + 30
        return Feed(source: .microphone, start: i == 0 ? -0.01 : drop - 59.8, end: min(drop, 600))
    }

    static let scenarios: [Scenario] = [
        Scenario(name: "nothing missing", length: 9, feeds: [
            Feed(source: .system, start: 0, end: 9), Feed(source: .microphone, start: 0, end: 9)]),
        Scenario(name: "both sources' first buffers straddle the first frame", length: 9, feeds: [
            Feed(source: .system, start: -0.03, end: 9), Feed(source: .microphone, start: -0.01, end: 9)]),
        Scenario(name: "the microphone drops out for 0.5 s", length: 9, feeds: [
            Feed(source: .system, start: -0.03, end: 9),
            Feed(source: .microphone, start: -0.01, end: 2.4), Feed(source: .microphone, start: 2.9, end: 9)]),
        Scenario(name: "system audio drops out for 0.5 s", length: 9, feeds: [
            Feed(source: .system, start: -0.03, end: 3.4), Feed(source: .system, start: 3.9, end: 9),
            Feed(source: .microphone, start: -0.01, end: 9)]),
        Scenario(name: "the microphone starts 0.7 s late", length: 9, feeds: [
            Feed(source: .system, start: -0.03, end: 9), Feed(source: .microphone, start: 0.7, end: 9)]),
        Scenario(name: "the writer can't keep up for a while", length: 90, feeds: [
            Feed(source: .system, start: -0.03, end: 90), Feed(source: .microphone, start: -0.01, end: 90)],
            fps: 5, pace: 10, spacing: 20, burst: 21...39),
        Scenario(name: "iPhone with a still screen, sound drops out for 0.5 s", length: 9, feeds: [
            Feed(source: .device, start: -0.01, end: 3.4), Feed(source: .device, start: 3.9, end: 9)], stillScreen: true),
        Scenario(name: "10 minutes, nothing missing", length: 600, feeds: [
            Feed(source: .system, start: -0.03, end: 600), Feed(source: .microphone, start: -0.01, end: 600)],
            fps: 1, pace: 40, spacing: 50),
        Scenario(name: "10 minutes, the microphone drops out for 0.2 s every minute", length: 600, feeds: [
            Feed(source: .system, start: -0.03, end: 600)] + dropsEveryMinute,
            fps: 1, pace: 40, spacing: 50),
        // Small differences are left until they add up to 50 ms, so that is what may remain.
        Scenario(name: "10 minutes, system audio's clock 200 ppm slow, the microphone's 200 ppm fast", length: 600, feeds: [
            Feed(source: .system, start: -0.03, end: 600, speed: 0.9998),
            Feed(source: .microphone, start: -0.01, end: 600, speed: 1.0002)],
            fps: 1, pace: 40, spacing: 50, tolerance: 0.055),
    ]

    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())
            .appendingPathComponent("work", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { print("ERROR \(error)"); exit(1) }

        // Each scenario has files of its own, so they run side by side.
        let failures = await withTaskGroup(of: Int.self) { group in
            for (i, scenario) in scenarios.enumerated() {
                group.addTask {
                    var lines = [scenario.name], failures = 0
                    do {
                        for (ok, message) in try await run(scenario, in: dir, id: i) {
                            lines.append((ok ? "  ok   " : "  FAIL ") + message)
                            if !ok { failures += 1 }
                        }
                    } catch {
                        lines.append("  ERROR \(error)")
                        failures += 1
                    }
                    print(lines.joined(separator: "\n"))
                    return failures
                }
            }
            var total = 0
            for await count in group { total += count }
            return total
        }
        print(failures == 0 ? "PASS" : "FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }

    static func run(_ scenario: Scenario, in dir: URL, id: Int) async throws -> [(Bool, String)] {
        var results: [(Bool, String)] = []
        /// How far each tone is from its flash; negative is early.
        func compare(_ tones: [Double], _ flashes: [Double], _ name: String) {
            guard tones.count == flashes.count else {
                results.append((false, "\(name): \(tones.count) tones, expected \(flashes.count)"))
                return
            }
            let offsets = zip(tones, flashes).map { $0 - $1 }
            results.append((offsets.allSatisfy { abs($0) <= scenario.tolerance },
                            "\(name): sound against picture " + offsets.map { String(format: "%+.0f", $0 * 1000) }.joined(separator: " ") + " ms"))
        }

        let master = dir.appendingPathComponent("\(id).mov")
        try await record(scenario, to: master)
        let info = try await MasterInfo.load(master)
        results.append((abs(info.duration - scenario.length) < 0.06, String(format: "lasts %.3f s, expected %.0f", info.duration, scenario.length)))

        let mixed = dir.appendingPathComponent("\(id)-mixed.mp4"), separate = dir.appendingPathComponent("\(id)-separate.mp4")
        for (url, isSeparate) in [(mixed, false), (separate, true)] {
            let options = ExportOptions(timeRange: nil, format: .mp4(ExportSettings()),
                                        audioTrackIDs: info.audioTracks.map(\.trackID), separateAudioTracks: isSeparate)
            try await MP4Exporter().export(master: master, options: options, to: url) { _ in }
        }

        for (url, name) in [(master, "master"), (separate, "MP4, separate")] {
            let flashes = try await flashStarts(in: url)
            guard flashes.count == scenario.flashes.count else {
                results.append((false, "\(name): \(flashes.count) flashes, expected \(scenario.flashes.count)"))
                continue
            }
            for track in try await MasterInfo.audioTracks(of: AVURLAsset(url: url)) {
                let own = scenario.flashes(of: track.source)
                let seen = zip(scenario.flashes, flashes).filter { own.contains($0.0) }.map(\.1)
                compare(try await toneStarts(in: url, track: track.trackID), seen, "\(name), \(track.source.rawValue)")
            }
        }
        compare(try await toneStarts(in: mixed), try await flashStarts(in: mixed), "MP4, mixed")
        return results
    }

    // MARK: - Recording generated video and sound

    /// Hands the writer everything in the order it would arrive, faster than real time.
    static func record(_ scenario: Scenario, to url: URL) async throws {
        let writer = try CaptureFileWriter(url: url, width: 320, height: 200, frameRate: 30, sources: scenario.sources)

        enum Item { case frame(white: Bool), sound(Feed, first: Int, count: Int) }
        var items: [(arrival: Double, item: Item)] = []
        var previous: Bool?
        for i in 0..<Int(scenario.length * scenario.fps) {
            let t = Double(i) / scenario.fps
            let white = scenario.flashes.contains { t >= $0 - 0.001 && t < $0 + toneLength - 0.001 }
            if !scenario.stillScreen || white != previous { items.append((t, .frame(white: white))) }
            previous = white
        }
        for feed in scenario.feeds {
            // The microphone runs at another rate and buffer size, as real ones do.
            let (rate, size) = feed.source == .microphone ? (44_100.0, 2048) : (48_000.0, 960)
            var first = 0
            let total = Int(((feed.end - feed.start) * rate * feed.speed).rounded())
            while first < total {
                let count = min(size, total - first)
                items.append((feed.start + Double(first + count) / (rate * feed.speed), .sound(feed, first: first, count: count)))
                first += count
            }
        }
        items.sort { $0.arrival < $1.arrival }

        let black = try picture(white: false), white = try picture(white: true)
        let tones = Dictionary(uniqueKeysWithValues: scenario.sources.map { ($0, scenario.flashes(of: $0)) })
        var began = ContinuousClock.now
        var started = false
        for entry in items {
            let due = began + .seconds(entry.arrival / scenario.pace)
            if scenario.burst?.contains(entry.arrival) != true, due - .now > .milliseconds(5) {
                try await Task.sleep(until: due, clock: .continuous)
            }
            switch entry.item {
            case .frame(let isWhite):
                nonisolated(unsafe) let sample = try frame(isWhite ? white : black, at: entry.arrival)
                writer.queue.sync { writer.appendCapturedVideo(sample) }
                if !started {
                    // Frames are lost while the encoder starts, so give it a moment.
                    started = true
                    try await Task.sleep(for: .milliseconds(700))
                    began = .now
                }
            case .sound(let feed, let first, let count):
                nonisolated(unsafe) let sample = sound(feed, from: first, count: count, tones: tones[feed.source]!)
                writer.queue.sync { writer.appendCapturedAudio(sample, source: feed.source) }
            }
        }
        try await writer.finish(endingAt: time(scenario.length))
    }

    static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: clock + seconds, preferredTimescale: 1_000_000_000)
    }

    static func picture(white: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { throw ExportError.cannotEncode("no pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), white ? 255 : 0, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    static func frame(_ picture: CVPixelBuffer, at seconds: Double) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: picture, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time(seconds), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format!,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { throw ExportError.cannotEncode("no frame") }
        return sample
    }

    static func sound(_ feed: Feed, from first: Int, count: Int, tones: [Double]) -> CMSampleBuffer {
        let rate = feed.source == .microphone ? 44_100.0 : 48_000.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(feed.source.channelCount))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        let start = feed.start + Double(first) / (rate * feed.speed), end = start + Double(count) / rate
        let near = tones.filter { $0 < end + 0.01 && $0 + toneLength > start - 0.01 }
        for channel in 0..<feed.source.channelCount {
            let samples = buffer.floatChannelData![channel]
            samples.update(repeating: 0, count: count)
            for tone in near {
                for i in 0..<count {
                    let t = start + Double(i) / (rate * feed.speed)
                    if t >= tone, t < tone + toneLength { samples[i] = Float(cos(2 * .pi * 1000 * t) * 0.4) }
                }
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: time(start), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: count, sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                       flags: 0, bufferList: buffer.audioBufferList)
        return sample!
    }

    // MARK: - Measuring

    /// When each flash starts, in seconds.
    static func flashStarts(in url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var starts: [Double] = [], wasWhite = false
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let middle = CVPixelBufferGetHeight(pixels) / 2 * CVPixelBufferGetBytesPerRow(pixels) + CVPixelBufferGetWidth(pixels) / 2 * 4
            let isWhite = CVPixelBufferGetBaseAddress(pixels)!.load(fromByteOffset: middle, as: UInt8.self) > 127
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            if isWhite, !wasWhite { starts.append(sample.presentationTimeStamp.seconds) }
            wasWhite = isWhite
        }
        return starts
    }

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
