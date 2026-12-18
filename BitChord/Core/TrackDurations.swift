import Foundation

/// Real track lengths, so the timeline and the end of a song are right for cached and
/// downloaded files too. AVPlayer misreads the length of YouTube's fragmented MP4s
/// (often about double), and the length YouTube Music lists is rounded to the second.
enum TrackDurations {
    private static let key = "trackDurations"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var store: [String: Double] =
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Double]) ?? [:]

    /// Called whenever YouTube tells us a stream's exact length.
    static func record(_ videoId: String, _ seconds: Double?) {
        guard let seconds, seconds > 1 else { return }
        lock.lock()
        store[videoId] = seconds
        if store.count > 3000 { store = Dictionary(uniqueKeysWithValues: store.shuffled().prefix(2000).map { ($0, $1) }) }
        let copy = store
        lock.unlock()
        UserDefaults.standard.set(copy, forKey: key)
    }

    static func recorded(_ videoId: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return store[videoId]
    }

    /// The best-known length of a song stored in `file`; nil lets AVPlayer decide
    /// (right for Opus CAF files, which carry an exact length).
    static func length(of song: Song, file: URL) -> Double? {
        if let known = recorded(song.videoId) { return known }
        if file.pathExtension.lowercased() == "m4a", let read = mp4Length(file) {
            record(song.videoId, read)
            return read
        }
        if file.pathExtension.lowercased() == "caf" { return nil }
        return song.durationSeconds
    }

    /// The length of a YouTube DASH audio file, from its segment index ('sidx') box,
    /// or from the movie header when there is one with a length in it.
    static func mp4Length(_ file: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 256 * 1024), head.count > 16 else { return nil }
        let bytes = [UInt8](head)

        func u32(_ i: Int) -> UInt64? {
            guard i + 4 <= bytes.count else { return nil }
            return UInt64(bytes[i]) << 24 | UInt64(bytes[i + 1]) << 16 | UInt64(bytes[i + 2]) << 8 | UInt64(bytes[i + 3])
        }
        func u64(_ i: Int) -> UInt64? {
            guard let hi = u32(i), let lo = u32(i + 4) else { return nil }
            return hi << 32 | lo
        }
        func u16(_ i: Int) -> Int? {
            guard i + 2 <= bytes.count else { return nil }
            return Int(bytes[i]) << 8 | Int(bytes[i + 1])
        }

        var offset = 0
        var mvhdSeconds: Double?
        while offset + 8 <= bytes.count, let size32 = u32(offset) {
            let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) ?? ""
            var size = Int(size32)
            if size32 == 1, let big = u64(offset + 8) { size = Int(big) }
            if size < 8 { break }
            let body = offset + 8
            if type == "sidx" {
                guard bytes.indices.contains(body) else { break }
                let version = bytes[body]
                guard let timescale = u32(body + 8), timescale > 0 else { break }
                var p = body + 12 + (version == 0 ? 8 : 16)
                guard let count = u16(p + 2) else { break }
                p += 4
                var total: UInt64 = 0
                for _ in 0..<count {
                    guard let d = u32(p + 4) else { break }
                    total += d
                    p += 12
                }
                if total > 0 { return Double(total) / Double(timescale) }
            } else if type == "moov" {
                // Look inside for mvhd.
                var q = body
                while q + 8 <= min(bytes.count, offset + size), let s = u32(q) {
                    let t = String(bytes: bytes[(q + 4)..<(q + 8)], encoding: .ascii) ?? ""
                    if t == "mvhd", bytes.indices.contains(q + 8) {
                        let v = bytes[q + 8]
                        if v == 0, let ts = u32(q + 20), let d = u32(q + 24), ts > 0, d > 0, d != 0xFFFF_FFFF {
                            mvhdSeconds = Double(d) / Double(ts)
                        } else if v == 1, let ts = u32(q + 28), let d = u64(q + 32), ts > 0, d > 0, d != UInt64.max {
                            mvhdSeconds = Double(d) / Double(ts)
                        }
                        break
                    }
                    if s < 8 { break }
                    q += Int(s)
                }
            } else if type == "moof" || type == "mdat" {
                break
            }
            offset += size
        }
        return mvhdSeconds
    }
}
