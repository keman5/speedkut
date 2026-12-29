import AVFoundation
import UniformTypeIdentifiers

extension AVURLAsset {
    /// Keep the original URL for project management. Only AVFoundation sees the virtual MP4.
    static func editingAsset(for url: URL) async -> AVURLAsset {
        let options = [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        let original = AVURLAsset(url: url, options: options)
        guard url.isFileURL, ["mp4", "m4v"].contains(url.pathExtension.lowercased()),
              (try? await original.load(.isPlayable)) == false,
              let tracks = try? await original.loadTracks(withMediaType: .video),
              tracks.count == 1,
              let formats = try? await tracks[0].load(.formatDescriptions),
              formats.count == 1, Self.canUseHVC1(formats[0]),
              let reader = try? HEVCResourceLoader(url: url),
              let virtualURL = URL(string: "speedcut://local/\(UUID().uuidString).mp4")
        else { return original }

        let asset = AVURLAsset(url: virtualURL, options: options)
        let loader = asset.resourceLoader
        // AVAssetResourceLoader holds its delegate weakly. Tie the file handle to its lifetime.
        objc_setAssociatedObject(loader, Unmanaged.passUnretained(reader).toOpaque(), reader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        loader.setDelegate(reader, queue: DispatchQueue(label: "com.speedcut.hevc-reader", qos: .userInitiated))
        return asset
    }

    private static func canUseHVC1(_ format: CMFormatDescription) -> Bool {
        guard format.mediaSubType.rawValue == 0x68657631 else { return false } // hev1
        // hvc1 needs the VPS, SPS and PPS in the sample description, even before decoding a frame.
        var count = 0
        guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        ) == noErr else { return false }

        var types = Set<UInt8>()
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer, size >= 2 else { return false }
            types.insert((pointer[0] >> 1) & 0x3f)
        }
        return types.isSuperset(of: [32, 33, 34])
    }
}

private final class HEVCResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let file: FileHandle
    private let length: Int64
    private let tagOffset: Int64

    init?(url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        let length = try file.seekToEnd()
        let path = ["moov", "trak", "mdia", "minf", "stbl", "stsd", "hev1"]
        guard let offset = try Self.findTag(in: file, range: 0..<length, path: path[...]) else { return nil }
        self.file = file
        self.length = Int64(length)
        self.tagOffset = Int64(offset)
    }

    // Follow box boundaries, skipping mdat and sample tables regardless of their size.
    private static func findTag(in file: FileHandle, range: Range<UInt64>,
                                path: ArraySlice<String>) throws -> UInt64? {
        var position = range.lowerBound
        while range.upperBound - position >= 8 {
            try file.seek(toOffset: position)
            guard let header = try file.read(upToCount: 8), header.count == 8 else { return nil }
            let remaining = range.upperBound - position
            var size = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var headerSize: UInt64 = 8
            if size == 1 {
                guard let extended = try file.read(upToCount: 8), extended.count == 8 else { return nil }
                size = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                headerSize = 16
            } else if size == 0 {
                size = remaining
            }
            guard size >= headerSize, size <= remaining else { return nil }
            let type = String(decoding: header.suffix(4), as: UTF8.self)
            if type == path.first {
                if path.count == 1 { return position + 4 }
                // stsd has version/flags and entry_count before the sample entries.
                let prefix = headerSize + (type == "stsd" ? 8 : 0)
                if size > prefix, let offset = try findTag(
                    in: file, range: (position + prefix)..<(position + size), path: path.dropFirst()
                ) {
                    return offset
                }
            }
            position += size
        }
        return nil
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        do {
            if let info = request.contentInformationRequest {
                info.contentType = UTType.mpeg4Movie.identifier
                info.contentLength = length
                info.isByteRangeAccessSupported = true
                info.isEntireLengthAvailableOnDemand = true
            }
            if let data = request.dataRequest {
                try respond(to: data, request: request)
            }
            if !request.isCancelled { request.finishLoading() }
        } catch {
            request.finishLoading(with: error)
        }
        return true
    }

    private func respond(to data: AVAssetResourceLoadingDataRequest,
                         request: AVAssetResourceLoadingRequest) throws {
        var start = data.currentOffset
        guard data.requestedOffset >= 0, start >= data.requestedOffset, start <= length else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let end = data.requestsAllDataToEndOfResource ? length
            : data.requestedOffset + min(Int64(data.requestedLength), length - data.requestedOffset)
        try file.seek(toOffset: UInt64(start))
        while start < end && !request.isCancelled {
            let count = Int(min(end - start, 2 * 1024 * 1024))
            guard var bytes = try file.read(upToCount: count), !bytes.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // Requests can start or end in the middle of the four-byte sample entry type.
            let next = start + Int64(bytes.count)
            if start < tagOffset + 4 && next > tagOffset {
                for (index, byte) in "hvc1".utf8.enumerated() {
                    let offset = tagOffset + Int64(index)
                    if (start..<next).contains(offset) {
                        bytes[Int(offset - start)] = byte
                    }
                }
            }
            data.respond(with: bytes)
            start = next
        }
    }
}
