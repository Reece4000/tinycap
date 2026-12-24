import AVFoundation
import TinycapCore

/// M4A and WAV export of a sound recording, with the same choices as an MP4's sound: kept
/// sources are mixed into one track, or stay separate in an M4A with `separateAudioTracks`.
/// A WAV holds a single track, so it's always a mix.
struct SoundExporter: Exporter {
    let format: ExportFormat
    var fileExtension: String { format.fileExtension }

    func estimateSize(master: URL, options: ExportOptions, start: Double, end: Double) async throws -> Int64 {
        try await SizeEstimator.estimate(exporter: self, master: master, options: options,
                                         pieceLength: 2, start: start, end: end)
    }

    func export(
        master: URL,
        options: ExportOptions,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard options.format == .sound(format) else { throw ExportError.wrongFormat }
        let asset = AVURLAsset(url: master)
        let tracks = try await asset.loadTracks(withMediaType: .audio).filter { options.audioTrackIDs.contains($0.trackID) }
        guard !tracks.isEmpty else { throw ExportError.noSound }
        let duration = try await asset.load(.duration)
        let range = options.timeRange ?? CMTimeRange(start: .zero, duration: duration)

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        try? FileManager.default.removeItem(at: destination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: format == .wav ? .wav : .m4a)

        // One file track per group: everything mixed, or each source on its own. A source on
        // its own keeps its channel count, so the microphone alone is mono.
        let sources = try await MasterInfo.audioTracks(of: asset)
        let separate = format == .m4a && options.separateAudioTracks
        var lanes: [EncodePipe.Lane] = []
        for group in separate ? tracks.map({ [$0] }) : [tracks] {
            let source = group.count == 1 ? sources.first { $0.trackID == group[0].trackID }?.source ?? .system : .system
            var settings: [String: Any] = [
                AVSampleRateKey: AudioSource.sampleRate,
                AVNumberOfChannelsKey: source.channelCount,
            ]
            if format == .wav {
                settings[AVFormatIDKey] = kAudioFormatLinearPCM
                settings[AVLinearPCMBitDepthKey] = 16
                settings[AVLinearPCMIsFloatKey] = false
                settings[AVLinearPCMIsNonInterleaved] = false
                settings[AVLinearPCMIsBigEndianKey] = false
            } else {
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                settings[AVEncoderBitRateKey] = source.bitrate
            }
            let lane = try MP4Exporter.mixedSoundLane(for: group, reader: reader, writer: writer, outputSettings: settings)
            if separate { lane.input.metadata = try await group[0].load(.metadata) }
            lanes.append(lane)
        }
        lanes[0].reportsProgress = true

        let pipe = EncodePipe(reader: reader, lanes: lanes, writer: writer, range: range, progress: progress)
        do {
            try await pipe.run()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
