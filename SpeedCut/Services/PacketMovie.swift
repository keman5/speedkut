import AVFoundation

/// Avoid a remote sample-cursor lookup for every frame of long, simple MP4s.
/// The demuxer supplies ordered compressed data. AVMutableMovie writes the
/// format changes and the edits that trim AAC packets at each user cut.
enum PacketMovie {
    enum Failure: Error { case unsupported, sample, edit }

    private final class Reader {
        let handle: OpaquePointer
        let format: CMFormatDescription
        var packet = SCMediaPacket()
        var start: CMTime { CMTime(value: packet.start, timescale: packet.timescale) }
        var duration: CMTime { CMTime(value: packet.duration, timescale: packet.timescale) }
        var end: CMTime { start + duration }
        var eof = false

        init(_ url: URL, track: AVAssetTrack) async throws {
            let formats = try await track.load(.formatDescriptions)
            let segments = try await track.load(.segments)
            guard formats.count == 1, segments.count == 1,
                  segments[0].timeMapping.source == segments[0].timeMapping.target,
                  segments[0].timeMapping.target.start == .zero,
                  let reader = SCOpenPackets(url.path, track.mediaType == .audio) else { throw Failure.unsupported }
            handle = reader
            format = formats[0]
            try advance()
        }

        deinit { SCFreePackets(handle) }

        func advance() throws {
            try Task.checkCancellation()
            let result = SCReadPacket(handle, &packet)
            guard result >= 0 else { throw Failure.unsupported }
            eof = result == 0
        }

        func skip(to position: CMTime, session: ActiveExportSessionBox) throws {
            while !eof && end <= position {
                guard !session.isCancelled else { throw MediaEngineError.exportCancelled }
                try advance()
            }
            guard !eof, start <= position else { throw Failure.unsupported }
        }

        func append(to track: AVMutableMovieTrack, at time: CMTime, length: CMTime, advancePacket: Bool = true) throws {
            try autoreleasepool {
                var block: CMBlockBuffer?
                var size = Int(packet.size)
                guard !eof, let bytes = packet.bytes, length > .zero,
                      CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                        blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size,
                        flags: 0, blockBufferOut: &block) == noErr, let block,
                      CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block,
                        offsetIntoDestination: 0, dataLength: size) == noErr else { throw Failure.sample }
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
            if advancePacket { try advance() }
        }
    }

    static func write(source: URL, asset: AVURLAsset, video: AVAssetTrack,
                      parts: [ExportTimeline.RenderPart], clips: [ClipSegment], work: URL,
                      session: ActiveExportSessionBox, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let ranges = clips.map { ExportTimeline.range(start: $0.srcStart, duration: $0.duration) }
        let total = ranges.reduce(0.0) { $0 + $1.duration.seconds }
        guard source.isFileURL, total > 0, parts.count <= 64,
              zip(ranges, ranges.dropFirst()).allSatisfy({ $0.end <= $1.start }) else { throw Failure.unsupported }
        let original = try await Reader(source, track: video)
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
        picture.timescale = movie.timescale
        picture.preferredTransform = try await video.load(.preferredTransform)
        var sound: (Reader, AVMutableMovieTrack)?
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            let reader = try await Reader(source, track: audio)
            guard !reader.eof, let track = movie.addMutableTrack(withMediaType: .audio, copySettingsFrom: nil, options: nil)
            else { throw Failure.unsupported }
            track.mediaDataStorage = movie.defaultMediaDataStorage
            track.timescale = reader.packet.timescale
            sound = (reader, track)
        }
        let edges = parts.filter { !$0.copy }
        var encoded = [Int: Reader]()
        for (index, part) in parts.enumerated() where !part.copy {
            let range = part.range
            let clip = ClipSegment(id: ClipSegment.newID(), srcStart: range.start.seconds,
                                   srcEnd: range.end.seconds, markedDelete: false, tag: "")
            guard abs(clip.duration - range.duration.seconds) < 0.000001 else { throw Failure.unsupported }
            let url = work.appendingPathComponent("encoded_\(index).mp4")
            let done = Double(encoded.count)
            try await DecodedExport.write(source: source, clips: [clip], output: url, videoOnly: true,
                                          session: session) { progress(0.5 * (done + $0) / Double(edges.count)) }
            let edgeAsset = AVURLAsset(url: url)
            guard let edge = try await edgeAsset.loadTracks(withMediaType: .video).first
            else { throw Failure.unsupported }
            let reader = try await Reader(url, track: edge)
            let dimensions = CMVideoFormatDescriptionGetDimensions(reader.format)
            guard dimensions.width == sourceSize.width, dimensions.height == sourceSize.height
            else { throw Failure.unsupported }
            encoded[index] = reader
        }

        // Media time includes complete AAC packets. Presentation time excludes
        // the leading/trailing fractions at each cut via insertMediaTimeRange.
        var cursor = CMTime.zero
        var audioTime = CMTime.zero
        var index = 0
        var lastProgress = -1.0
        for range in ranges {
            let destination = CMTimeRange(start: cursor, duration: range.duration)
            var audioStart = audioTime
            if let (audio, audioTrack) = sound {
                try audio.skip(to: range.start, session: session)
                if audioTime == .zero {
                    // QuickTime otherwise trims 2112 samples from the first
                    // edit and leaves a gap before the second. Supply three
                    // hidden AAC-LC packets using only the first retained data.
                    guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(audio.format),
                          description.pointee.mFramesPerPacket == 1024,
                          description.pointee.mSampleRate == Double(audio.packet.timescale)
                    else { throw Failure.unsupported }
                    let length = CMTime(value: 1024, timescale: audio.packet.timescale)
                    for _ in 0..<3 {
                        try audio.append(to: audioTrack, at: audioTime, length: length, advancePacket: false)
                        audioTime = audioTime + length
                    }
                }
                audioStart = audioTime + (range.start - audio.start)
            }
            var position = range.start
            while position < range.end {
                guard index < parts.count, parts[index].range.start == position,
                      parts[index].range.end <= range.end else { throw Failure.unsupported }
                let part = parts[index]
                let input = encoded[index] ?? original
                let start = part.copy ? position : CMTime.zero
                let limit = start + part.range.duration
                try input.skip(to: start, session: session)
                guard input.start == start, input.packet.sync else { throw Failure.unsupported }
                var covered = start
                while !input.eof && input.start < limit {
                    guard !session.isCancelled else { throw MediaEngineError.exportCancelled }
                    let time = cursor + (input.start - start)
                    if let (audio, track) = sound {
                        let until = min(part.range.end, position + (input.end - start))
                        while !audio.eof && audio.start < until {
                            let length = audio.duration
                            try audio.append(to: track, at: audioTime, length: length)
                            audioTime = audioTime + length
                        }
                    }
                    covered = input.end
                    try input.append(to: picture, at: time, length: min(input.end, limit) - input.start)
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
            guard picture.insertMediaTimeRange(destination, into: destination) else { throw Failure.edit }
            if let (_, track) = sound {
                let media = CMTimeRange(start: audioStart, duration: destination.duration)
                guard media.end <= audioTime, track.insertMediaTimeRange(media, into: destination)
                else { throw Failure.edit }
            }
        }
        guard index == parts.count, !session.isCancelled else { throw Failure.unsupported }
        try movie.writeHeader(to: file, fileType: .mov, options: [])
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
