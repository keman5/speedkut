import CryptoKit
import Foundation

struct ExportSourceIdentity: Codable, Equatable, Sendable {
    let fileName: String
    let fileSize: Int64
    // A sample match lets the user select a copy, but never authorizes overwriting it.
    let volume: UInt64?
    let fileNumber: UInt64?
    let preciseModification: Double?
    let contentSampleHash: String?
    var volumeUUID: String? = nil
    var middleSampleHash: String? = nil

    // Metadata only. Never read video bytes during folder scans or cache lookups.
    static func fingerprint(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let volume = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let date = attrs[.modificationDate] as? Date else { return nil }
        return key(volumeKey(url, fallback: volume.uint64Value), inode.uint64Value, date.timeIntervalSinceReferenceDate, size.int64Value)
    }

    var fingerprint: String? {
        guard let volume, let fileNumber, let preciseModification else { return nil }
        return Self.key(volumeUUID ?? String(volume), fileNumber, preciseModification, fileSize)
    }

    // Device numbers may change when an external disk is mounted again.
    private static func volumeKey(_ url: URL, fallback: UInt64) -> String {
        (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? String(fallback)
    }

    private static func key(_ volume: String, _ inode: UInt64, _ modified: Double, _ size: Int64) -> String {
        "\(volume)-\(inode)-\(modified.bitPattern)-\(size)"
    }

    private static let sampleBytes = 64 * 1024

    static func capture(for url: URL) -> ExportSourceIdentity? {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value, fileSize > 0 else { return nil }
        let modifiedAt = attributes[.modificationDate] as? Date
        guard let samples = computeSampleHash(for: url, fileSize: fileSize) else { return nil }
        return ExportSourceIdentity(
            fileName: url.lastPathComponent,
            fileSize: fileSize,
            volume: (attributes[.systemNumber] as? NSNumber)?.uint64Value,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            preciseModification: modifiedAt?.timeIntervalSinceReferenceDate,
            contentSampleHash: samples.ends,
            volumeUUID: (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString),
            middleSampleHash: samples.middle
        )
    }

    // For restoring edit decisions only. Export still validates the exact file identity.
    var editSample: String? {
        contentSampleHash.map { $0 + ":" + (middleSampleHash ?? "") }
    }

    static func editSample(for url: URL, fingerprint: String?) async -> String? {
        guard let fingerprint else { return nil }
        return await Task.detached(priority: .utility) {
            guard let record = capture(for: url), record.fingerprint == fingerprint,
                  Self.fingerprint(for: url) == fingerprint else { return nil }
            return record.editSample
        }.value
    }

    func matches(url: URL) -> Bool {
        guard let current = Self.capture(for: url) else { return false }
        return matches(current)
    }

    func matches(_ current: Self) -> Bool {
        guard sameSamples(as: current), let volume, let fileNumber, let preciseModification else { return false }
        return current.volume == volume && current.fileNumber == fileNumber &&
            current.preciseModification == preciseModification
    }

    var hasFileIdentity: Bool { volume != nil && fileNumber != nil && preciseModification != nil }

    func sameSamples(as current: Self) -> Bool {
        guard fileName == current.fileName, fileSize == current.fileSize,
              let contentSampleHash, current.contentSampleHash == contentSampleHash else { return false }
        if let middleSampleHash, current.middleSampleHash != middleSampleHash { return false }
        return true
    }

    private static func computeSampleHash(for url: URL, fileSize: Int64) -> (ends: String, middle: String?)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        let headCount = Int(min(Int64(sampleBytes), fileSize))
        guard let headData = try? handle.read(upToCount: headCount), headData.count == headCount else {
            return nil
        }
        hasher.update(data: headData)

        if fileSize > Int64(sampleBytes) {
            let tailOffset = UInt64(max(0, fileSize - Int64(sampleBytes)))
            do {
                try handle.seek(toOffset: tailOffset)
                guard let tailData = try handle.read(upToCount: sampleBytes), tailData.count == sampleBytes else { return nil }
                hasher.update(data: tailData)
            } catch {
                return nil
            }
        }
        var middle: String?
        if fileSize > 2 * Int64(sampleBytes) {
            do {
                try handle.seek(toOffset: UInt64((fileSize - Int64(sampleBytes)) / 2))
                guard let data = try handle.read(upToCount: sampleBytes), data.count == sampleBytes else { return nil }
                middle = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            } catch { return nil }
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), middle)
    }
}

final class ScopedAccessHandle: @unchecked Sendable {
    let url: URL
    private let needsStop: Bool
    private var stopped = false
    private let lock = NSLock()

    init(url: URL, needsStop: Bool) {
        self.url = url
        self.needsStop = needsStop
    }

    func stop() {
        lock.lock()
        let shouldStop = needsStop && !stopped
        stopped = true
        lock.unlock()
        if shouldStop {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        stop()
    }
}
