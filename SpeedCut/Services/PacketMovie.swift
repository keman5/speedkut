import AVFoundation

/// Avoid a remote sample-cursor lookup for every frame of long, simple MP4s.
/// The demuxer supplies ordered compressed data. AVMutableMovie writes the
/// format changes and the edits that trim AAC packets at each user cut.
enum PacketMovie {
    enum Failure: Error { case unsupported, sample, edit }

    private final class Reader {
        let handle: OpaquePointer
        private(set) var format: CMFormatDescription
        private var configurations = [Data: CMFormatDescription]()
        var packet = SCMediaPacket()
        private let videoOffset: CMTime
        var start: CMTime { CMTime(value: packet.start, timescale: packet.timescale) - videoOffset }
        var duration: CMTime { CMTime(value: packet.duration, timescale: packet.timescale) }
        var end: CMTime { start + duration }
        var eof = false

        init(_ url: URL, track: AVAssetTrack, rawVideo: Bool = false) async throws {
            let formats = try await track.load(.formatDescriptions)
            let audio = track.mediaType == .audio
            guard let first = formats.first, !audio || formats.count == 1 else { throw Failure.unsupported }
            if audio {
                videoOffset = .zero // AudioWriter applies the audio edits independently.
            } else {
                if rawVideo {
                    videoOffset = .zero
                } else {
                    let segments = try await track.load(.segments)
                    guard segments.count == 1, let edit = segments.first?.timeMapping,
                          edit.target.start == .zero, edit.source.start.isNumeric, edit.source.start >= .zero,
                          edit.source.duration == edit.target.duration else { throw Failure.unsupported }
                    videoOffset = edit.source.start
                }
                // A previous mixed export switches between the source and
                // encoded edges. Resolve the active sample entry by avcC,
                // even when the corresponding GOP is skipped by this cut.
                let size = CMVideoFormatDescriptionGetDimensions(first)
                for entry in formats {
                    let dimensions = CMVideoFormatDescriptionGetDimensions(entry)
                    guard entry.mediaSubType == .h264, dimensions.width == size.width, dimensions.height == size.height,
                          let atoms = CMFormatDescriptionGetExtension(entry,
                              extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
                          let config = atoms["avcC"] as? Data, configurations[config] == nil
                    else { throw Failure.unsupported }
                    configurations[config] = entry
                }
            }
            guard let reader = SCOpenPackets(url.path, audio) else { throw Failure.unsupported }
            handle = reader
            format = first
            try advance()
        }

        deinit { SCFreePackets(handle) }

        func advance() throws {
            try Task.checkCancellation()
            let result = SCReadPacket(handle, &packet)
            guard result >= 0 else { throw Failure.unsupported }
            eof = result == 0
            if !eof, let bytes = packet.configuration {
                let config = Data(bytes: bytes, count: packet.configurationSize)
                guard let entry = configurations[config] else { throw Failure.unsupported }
                format = entry
            }
        }

        func skip(to position: CMTime, session: ActiveExportSessionBox) throws {
            while !eof && end <= position {
                guard !session.isCancelled else { throw MediaEngineError.exportCancelled }
                try advance()
            }
            guard !eof, start <= position else { throw Failure.unsupported }
        }

        func append(to track: AVMutableMovieTrack, at time: CMTime, length: CMTime, padding: [UInt8]? = nil) throws {
            try autoreleasepool {
                var block: CMBlockBuffer?
                var size = padding?.count ?? Int(packet.size)
                guard !eof, let bytes = packet.bytes, length > .zero,
                      CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                        blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size,
                        flags: 0, blockBufferOut: &block) == noErr, let block else { throw Failure.sample }
                func copy(_ data: UnsafeRawPointer) -> OSStatus {
                    CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: size)
                }
                let status = padding?.withUnsafeBytes { copy($0.baseAddress!) } ?? copy(bytes)
                guard status == noErr else { throw Failure.sample }
                let pts = CMTimeConvertScale(time, timescale: track.timescale, method: .default)
                var timing = CMSampleTimingInfo(duration: length, presentationTimeStamp: pts,
                                                 decodeTimeStamp: track.mediaType == .audio ? .invalid : pts)
                var sample: CMSampleBuffer?
                guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
                      let sample else { throw Failure.sample }
                if !packet.sync {
                    guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
                    else { throw Failure.sample }
                    let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                    CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
                }
                try track.append(sample, decodeTime: nil, presentationTime: nil)
            }
            if padding == nil { try advance() }
        }
    }

    /// AAC packets straddle cuts. Copy whole packets in media time, then
    /// restore the exact presentation interval with a separate edit per span.
    private final class AudioWriter {
        let reader: Reader
        let track: AVMutableMovieTrack
        let spans: [CMTimeMapping]
        var index = 0
        var mediaTime = CMTime.zero
        var editStart: CMTime?
        var copiedThrough = CMTime.zero
        let channels: UInt32

        init(source: URL, audio: AVAssetTrack, movie: AVMutableMovie, ranges: [CMTimeRange]) async throws {
            var edits = try await audio.load(.segments).map(\.timeMapping)
            let scale = try await audio.load(.naturalTimeScale)
            let priming = CMTime(value: 2112, timescale: scale)
            if edits.count >= 2, edits[0].target.start == .zero,
               edits[0].source.start == priming, edits[0].source.duration == edits[0].target.duration,
               !edits[1].source.isValid, edits[1].target.start == edits[0].target.end,
               edits[1].target.duration == priming,
               try MovieBoxes.hasZeroOriginEdit(source, trackID: audio.trackID, duration: edits[1].target.end) {
                let first = CMTimeRange(start: .zero, end: edits[1].target.end)
                edits.replaceSubrange(0...1, with: [CMTimeMapping(source: first, target: first)])
            }
            // A real gap has no AAC packets. Keep it on the presentation clock,
            // including the unrepresented tail after the last audio edit.
            let bounds = try await audio.load(.timeRange)
            var mappings = [CMTimeMapping]()
            var cursor = CMTime.zero
            for range in ranges {
                var position = range.start
                func empty(until end: CMTime) {
                    guard end > position else { return }
                    let gap = CMTimeRange(start: cursor, duration: end - position)
                    mappings.append(CMTimeMapping(source: .invalid, target: gap))
                    cursor = gap.end
                    position = end
                }
                for map in edits {
                    let overlap = CMTimeRangeGetIntersection(range, otherRange: map.target)
                    guard overlap.duration > .zero else { continue }
                    if overlap.start <= bounds.start { empty(until: overlap.start) }
                    guard overlap.start == position else { throw Failure.unsupported }
                    let input: CMTimeRange
                    if map.source.isValid {
                        guard map.source.duration == map.target.duration else { throw Failure.unsupported }
                        let start = map.source.start + (overlap.start - map.target.start)
                        input = CMTimeRange(start: start, duration: overlap.duration)
                    } else {
                        input = .invalid
                    }
                    let output = CMTimeRange(start: cursor, duration: overlap.duration)
                    if let last = mappings.last, input.isValid, last.source.isValid,
                       last.source.end == input.start, last.target.end == output.start {
                        mappings[mappings.count - 1] = CMTimeMapping(
                            source: CMTimeRange(start: last.source.start, end: input.end),
                            target: CMTimeRange(start: last.target.start, end: output.end))
                    } else {
                        mappings.append(CMTimeMapping(source: input, target: output))
                    }
                    position = overlap.end
                    cursor = output.end
                }
                if position >= bounds.end || range.end <= bounds.start { empty(until: range.end) }
                guard position == range.end else { throw Failure.unsupported }
            }
            // A trailing empty edit is implicit. Do not extend the audio track
            // or the movie beyond its last actual sample.
            while mappings.last?.source.isValid == false { mappings.removeLast() }
            guard !mappings.isEmpty else { throw Failure.unsupported }
            spans = mappings
            reader = try await Reader(source, track: audio)
            guard !reader.eof, let track = movie.addMutableTrack(withMediaType: .audio, copySettingsFrom: nil, options: nil),
                  let description = CMAudioFormatDescriptionGetStreamBasicDescription(reader.format),
                  description.pointee.mFramesPerPacket == 1024,
                  description.pointee.mSampleRate == Double(reader.packet.timescale)
            else { throw Failure.unsupported }
            channels = description.pointee.mChannelsPerFrame
            track.mediaDataStorage = movie.defaultMediaDataStorage
            track.timescale = reader.packet.timescale
            self.track = track
        }

        func write(until time: CMTime, session: ActiveExportSessionBox) throws {
            while index < spans.count {
                let span = spans[index]
                guard time > span.target.start else { return }
                if !span.source.isValid {
                    track.insertEmptyTimeRange(span.target)
                    index += 1
                    continue
                }
                if editStart == nil {
                    // Hide complete AAC packets before each edit. The decoder needs the
                    // preceding transform window, even when the user cut is packet-aligned.
                    let packet = CMTime(value: 1024, timescale: track.timescale)
                    let first = mediaTime == .zero
                    let lead = first ? CMTimeMultiply(packet, multiplier: 3) : packet
                    let from = max(.zero, span.source.start - lead)
                    if from > copiedThrough {
                        try reader.skip(to: from, session: session)
                        copiedThrough = reader.start
                    }
                    // QuickTime auto-trims 2112 samples at the head. When there are
                    // too few real predecessors, prepend silent AAC-LC raw_data_blocks
                    // (zero spectral bands, SCE or CPE), never repeat audible content.
                    if first {
                        while mediaTime + (span.source.start - copiedThrough) < lead {
                            guard reader.format.mediaSubType.rawValue == kAudioFormatMPEG4AAC,
                                  channels == 1 || channels == 2 else { throw Failure.unsupported }
                            let silence: [UInt8] = channels == 1 ? [0x01, 0x18, 0x20, 0x07]
                                : [0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c]
                            try reader.append(to: track, at: mediaTime, length: packet, padding: silence)
                            mediaTime = mediaTime + packet
                        }
                    }
                    // Sub-packet gaps may reuse the last packet already in the movie.
                    editStart = mediaTime + (span.source.start - copiedThrough)
                }
                let limit = span.source.start + (min(time, span.target.end) - span.target.start)
                guard let start = editStart else { throw Failure.edit }
                while !reader.eof && reader.start < limit && mediaTime < start + span.target.duration {
                    guard !session.isCancelled else { throw MediaEngineError.exportCancelled }
                    let length = reader.duration
                    copiedThrough = reader.end
                    try reader.append(to: track, at: mediaTime, length: length)
                    mediaTime = mediaTime + length
                }
                guard time >= span.target.end else { return }
                let media = CMTimeRange(start: start, duration: span.target.duration)
                guard media.end <= mediaTime, track.insertMediaTimeRange(media, into: span.target)
                else { throw Failure.edit }
                editStart = nil
                index += 1
            }
        }
    }

    // AVMutableMovie.append omits AAC roll recovery. Without it Apple also
    // discards 2112 samples *after* applying the explicit media edit. Declare
    // one predecessor for every packet, as in a passthrough AAC-LC track.
    // Only touch our unpublished two-track movie, whose audio table ends at EOF.
    private static func declareAACPreroll(in url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        func box(_ type: String, in range: Range<UInt64>) throws -> (tag: UInt64, body: Range<UInt64>) {
            guard let box = try MovieBoxes.find(in: file, range: range, path: [type]) else { throw Failure.edit }
            return box
        }
        let movie = try box("moov", in: 0..<end)
        let video = try box("trak", in: movie.body)
        let audio = try box("trak", in: video.body.upperBound..<movie.body.upperBound)
        let media = try box("mdia", in: audio.body)
        let info = try box("minf", in: media.body)
        let table = try box("stbl", in: info.body)
        guard try MovieBoxes.find(in: file, range: table.body, path: ["stsd", "mp4a"]) != nil else {
            throw Failure.unsupported
        }
        let description = try MovieBoxes.find(in: file, range: table.body, path: ["sgpd"])
        let groups = try MovieBoxes.find(in: file, range: table.body, path: ["sbgp"])
        if description != nil && groups != nil { return }
        let sizes = try box("stsz", in: table.body).body
        guard description == nil, groups == nil, sizes.count >= 12 else { throw Failure.edit }
        try file.seek(toOffset: sizes.lowerBound + 8)
        guard let count = try file.read(upToCount: 4), count.count == 4 else { throw Failure.edit }
        func word(_ value: UInt32) -> Data {
            withUnsafeBytes(of: value.bigEndian) { Data($0) }
        }
        var roll = word(26) + Data("sgpd".utf8) + word(1 << 24) + Data("roll".utf8)
        roll += word(2) + word(1) + Data([0xff, 0xff]) // signed roll_distance = -1
        roll += word(28) + Data("sbgp".utf8) + word(0) + Data("roll".utf8)
        roll += word(1) + count + word(1)
        for parent in [table, info, media, audio, movie] {
            guard parent.body.upperBound == end, parent.body.lowerBound == parent.tag + 4,
                  let size = UInt32(exactly: parent.body.count + 8 + roll.count) else { throw Failure.edit }
            try file.seek(toOffset: parent.tag - 4)
            try file.write(contentsOf: word(size))
        }
        try file.seek(toOffset: end)
        try file.write(contentsOf: roll)
    }

    // Only completed, atomically published edge files in this job directory
    // may survive an interruption. A new export or source gets its own receipts.
    private struct EdgeReceipt: Codable {
        let revision: Int
        let source: ExportSourceIdentity
        let rawVideo: Bool
        let start: Double
        let end: Double
        let output: ExportFileStamp
    }

    static func write(source: URL, asset: AVURLAsset, video: AVAssetTrack,
                      parts: [ExportTimeline.RenderPart], clips: [ClipSegment], work: URL,
                      resumeSource: ExportSourceIdentity? = nil,
                      session: ActiveExportSessionBox, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let ranges = clips.map { ExportTimeline.range(start: $0.srcStart, duration: $0.duration) }
        let total = ranges.reduce(0.0) { $0 + $1.duration.seconds }
        guard source.isFileURL, total > 0, parts.count <= 64,
              zip(ranges, ranges.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw Failure.unsupported }
        // Fragmented MP4 can report no video_delay before the demuxer sees a reordered packet.
        // Reject the track before creating the movie or encoding any of its edges.
        guard try await !video.load(.requiresFrameReordering) else { throw Failure.unsupported }
        let edits = try await video.load(.segments).map(\.timeMapping)
        let rawVideo = edits.count > 1
        var mediaStarts = [CMTime]()
        var previousEnd = CMTime.zero
        for part in parts {
            var start = part.range.start
            if rawVideo {
                guard let edit = edits.first(where: { $0.target.containsTime(start) }),
                      edit.source.start.isNumeric, edit.source.duration == edit.target.duration,
                      part.range.end <= edit.target.end else { throw Failure.unsupported }
                start = edit.source.start + (start - edit.target.start)
                guard start >= previousEnd else { throw Failure.unsupported }
                previousEnd = start + part.range.duration
            }
            mediaStarts.append(start)
        }
        let original = try await Reader(source, track: video, rawVideo: rawVideo)
        // Apple decoders can reject a format switch on very small pictures.
        guard original.format.mediaSubType == .h264 else { throw Failure.unsupported }
        let sourceSize = CMVideoFormatDescriptionGetDimensions(original.format)
        guard min(sourceSize.width, sourceSize.height) >= 180 else { throw Failure.unsupported }
        let file = work.appendingPathComponent("tmp_packets.mov")
        let movie = try AVMutableMovie(settingsFrom: nil, options: nil)
        movie.timescale = 60000
        // Create the media container before appending the first packet.
        try movie.writeHeader(to: file, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: file, options: nil)
        guard let picture = movie.addMutableTrack(withMediaType: .video, copySettingsFrom: nil, options: nil)
        else { throw Failure.unsupported }
        picture.mediaDataStorage = movie.defaultMediaDataStorage
        guard !original.eof else { throw Failure.unsupported }
        // A source-only clock can round user edits (e.g. 4.95 s on a 15360 Hz track).
        // Preserve both source packet boundaries and the encoded edge clock.
        var a = Int64(original.packet.timescale)
        var b: Int64 = 48000
        while b != 0 { (a, b) = (b, a % b) }
        guard let clock = Int32(exactly: Int64(original.packet.timescale) / a * 48000) else { throw Failure.unsupported }
        picture.timescale = clock
        picture.preferredTransform = try await video.load(.preferredTransform)
        var sound: AudioWriter?
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            sound = try await AudioWriter(source: source, audio: audio, movie: movie, ranges: ranges)
        }
        let edges = parts.filter { !$0.copy }
        let bounds = try await video.load(.timeRange)
        let selections = ranges.map { CMTimeRangeGetIntersection($0, otherRange: bounds) }
        var next = 0
        for range in selections {
            guard range.duration > .zero else { throw Failure.unsupported }
            var position = range.start
            while position < range.end {
                guard next < parts.count, parts[next].range.start == position,
                      parts[next].range.end <= range.end, parts[next].range.duration > .zero,
                      parts[next].copy || parts[next].range.duration.seconds >= 0.1 - 1e-8
                else { throw Failure.unsupported }
                position = parts[next].range.end
                next += 1
            }
        }
        guard next == parts.count else { throw Failure.unsupported }
        // These edges are written serially in source order. Reuse the same decoder
        // so each cut can seek without reopening and probing the entire source.
        lazy var edgeDecoder = VideoDecoder(source, rawVideo: rawVideo)
        let cache = work.deletingLastPathComponent().appendingPathComponent("packet-edges")
        let resumable = resumeSource?.hasFileIdentity == true && resumeSource?.matches(url: source) == true
        if resumable { try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
        var encoded = [Int: Reader]()
        for (index, part) in parts.enumerated() where !part.copy {
            guard !session.isCancelled, !Task.isCancelled else { throw MediaEngineError.exportCancelled }
            let range = CMTimeRange(start: mediaStarts[index], duration: part.range.duration)
            let clip = ClipSegment(id: ClipSegment.newID(), srcStart: range.start.seconds,
                                   srcEnd: range.end.seconds, markedDelete: false, tag: "")
            guard abs(clip.duration - range.duration.seconds) < 0.000001 else { throw Failure.unsupported }
            let url = (resumable ? cache : work).appendingPathComponent("encoded_\(index).mp4")
            let receipt = url.appendingPathExtension("json")
            let done = Double(encoded.count)
            if resumable, let data = try? Data(contentsOf: receipt),
               let saved = try? JSONDecoder().decode(EdgeReceipt.self, from: data),
               saved.revision == ExportJob.currentMixedRevision, saved.source == resumeSource,
               saved.rawVideo == rawVideo, saved.start == clip.srcStart, saved.end == clip.srcEnd,
               ExportFileStamp(url) == saved.output {
                progress(0.5 * (done + 1) / Double(edges.count))
            } else {
                guard let edgeDecoder else { throw Failure.unsupported }
                try await DecodedExport.write(source: source, clips: [clip], output: url, edgeDecoder: edgeDecoder,
                    session: session) { progress(0.5 * (done + $0) / Double(edges.count)) }
                if resumable, let resumeSource, let stamp = ExportFileStamp(url) {
                    let saved = EdgeReceipt(revision: ExportJob.currentMixedRevision, source: resumeSource,
                        rawVideo: rawVideo, start: clip.srcStart, end: clip.srcEnd, output: stamp)
                    try? JSONEncoder().encode(saved).write(to: receipt, options: .atomic)
                }
            }
            let edgeAsset = AVURLAsset(url: url)
            guard let edge = try await edgeAsset.loadTracks(withMediaType: .video).first
            else { throw Failure.unsupported }
            let reader = try await Reader(url, track: edge)
            let dimensions = CMVideoFormatDescriptionGetDimensions(reader.format)
            guard dimensions.width == sourceSize.width, dimensions.height == sourceSize.height
            else { throw Failure.unsupported }
            encoded[index] = reader
        }

        var cursor = CMTime.zero
        var index = 0
        var lastProgress = -1.0
        var presentation = CMTime.zero
        for (selection, range) in zip(ranges, selections) {
            let destination = CMTimeRange(start: presentation + (range.start - selection.start), duration: range.duration)
            let media = CMTimeRange(start: cursor, duration: range.duration)
            var position = range.start
            while position < range.end {
                let part = parts[index]
                let input = encoded[index] ?? original
                let start = part.copy ? mediaStarts[index] : CMTime.zero
                let limit = start + part.range.duration
                try input.skip(to: start, session: session)
                guard input.start == start, input.packet.sync else { throw Failure.unsupported }
                var covered = start
                while !input.eof && input.start < limit {
                    guard !session.isCancelled else { throw MediaEngineError.exportCancelled }
                    let time = cursor + (input.start - start)
                    let length = min(input.end, limit) - input.start
                    try sound?.write(until: part.targetStart + (input.start - start) + length, session: session)
                    covered = input.end
                    try input.append(to: picture, at: time, length: length)
                    if time.seconds - lastProgress >= max(0.25, total / 500) {
                        progress(0.5 + 0.5 * time.seconds / total)
                        lastProgress = time.seconds
                    }
                }
                guard part.copy ? covered == limit : covered >= limit && (covered - limit).seconds < 0.05
                else { throw Failure.unsupported }
                cursor = cursor + part.range.duration
                position = part.range.end
                index += 1
            }
            if destination.start > picture.timeRange.end {
                picture.insertEmptyTimeRange(CMTimeRange(start: picture.timeRange.end, end: destination.start))
            }
            guard picture.insertMediaTimeRange(media, into: destination) else { throw Failure.edit }
            presentation = presentation + selection.duration
            try sound?.write(until: presentation, session: session)
        }
        if let sound, sound.index != sound.spans.count { throw Failure.edit }
        guard index == parts.count, !session.isCancelled else { throw Failure.unsupported }
        try movie.writeHeader(to: file, fileType: .mov, options: [])
        if sound != nil { try declareAACPreroll(in: file) }
        guard !session.isCancelled, !Task.isCancelled else { throw MediaEngineError.exportCancelled }
        let output = work.deletingLastPathComponent().appendingPathComponent("stitched.mov")
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: file)
        } else {
            try FileManager.default.moveItem(at: file, to: output)
        }
        progress(1)
        return output
    }
}
