import Foundation
import Darwin

/// Incremental JSONL utilities: tracks byte offsets so we only parse appended data.
enum FileScanner {
    /// Reject malformed counters before arithmetic, rather than after constructing a turn.
    static func tokenCount(_ value: Any?) -> Int64 {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)),
              number.compare(NSNumber(value: 0)) != .orderedAscending,
              number.compare(NSNumber(value: TurnRecord.maxTokens)) != .orderedDescending else { return 0 }
        return number.int64Value
    }


    private struct FileListCache {
        let files: [String]
        /// Every visited directory is part of the cache key. A changed
        /// directory mtime invalidates the whole traversal, including nested
        /// additions that do not change the root directory's mtime.
        let directoryMTimes: [String: Int64]
    }

    private final class FileListCacheStore: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: FileListCache] = [:]
    }

    private static let listCache = FileListCacheStore()

    struct Stat {
        let size: Int64
        let mtime: Int64
        /// Stable file identity for rotation/replacement detection.
        let identity: Int64
    }

    static func fileStat(_ path: String) -> Stat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return Stat(size: st.st_size, mtime: mtime, identity: Int64(st.st_ino))
    }

    /// Directory mtime (changes when entries are added/removed).
    static func dirMT(_ path: String) -> Int64? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    /// Lists JSONL files while reusing a traversal until any visited
    /// directory changes. The cache is keyed by root and depth and validates
    /// every directory mtime, so a new nested file can never remain hidden.
    static func listFiles(_ root: String, maxDepth: Int = 3, extensions: [String] = ["jsonl"]) -> [String] {
        let cacheKey = "\(root)\u{1F} \(maxDepth)\u{1F}\(extensions.joined(separator: ","))"
        listCache.lock.lock()
        if let cached = listCache.values[cacheKey],
           cached.directoryMTimes[root] != nil,
           cached.directoryMTimes.allSatisfy({ dirMT($0.key) == $0.value }) {
            let files = cached.files
            listCache.lock.unlock()
            return files
        }
        listCache.lock.unlock()

        var out: [String] = []
        var directories: [String: Int64] = [:]
        var stack: [(String, Int)] = [(root, 0)]
        let fm = FileManager.default
        while let (dir, depth) = stack.popLast() {
            if let mt = dirMT(dir) { directories[dir] = mt }
            guard depth < maxDepth else { continue }
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for e in entries {
                if e.hasPrefix(".") { continue }
                let full = (dir as NSString).appendingPathComponent(e)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    stack.append((full, depth + 1))
                } else if extensions.contains((e as NSString).pathExtension) {
                    out.append(full)
                }
            }
        }
        listCache.lock.lock()
        listCache.values[cacheKey] = FileListCache(files: out, directoryMTimes: directories)
        listCache.lock.unlock()
        return out
    }


    /// Streams parsed JSON objects from `path` with their absolute byte
    /// offsets (stable event identity). Partial trailing lines are not
    /// consumed; shrunken files rescan from 0.
    ///
    /// Pass fromOffset = 0 when the file's mtime changed but its size stayed
    /// >= the cursor — an in-place rewrite is otherwise invisible.
    ///
    /// Only the current line is retained, so large initial scans do not
    /// duplicate the entire suffix. Each synchronous callback has its own
    /// autorelease pool: Foundation's JSON objects and callback temporaries
    /// must not accumulate for the lifetime of a collector queue work item.
    @discardableResult
    static func forEachNewJSONLine(path: String, fromOffset: Int64, maxOffset: Int64? = nil,
                                   _ body: ((offset: Int64, obj: [String: Any])) -> Void) -> Int64 {
        guard let fh = FileHandle(forReadingAtPath: path) else { return fromOffset }
        defer { fh.closeFile() }
        let seekEnd = (try? fh.seekToEnd()) ?? 0
        let total = maxOffset.map { min(seekEnd, UInt64(max($0, 0))) } ?? seekEnd
        var start: UInt64 = 0
        if fromOffset > 0 && Int64(total) >= fromOffset {
            start = UInt64(fromOffset)
        }
        guard total > start else { return Int64(total) }
        do {
            try fh.seek(toOffset: start)
        } catch {
            return fromOffset
        }
        // Hard ceiling on a single unterminated JSON line so a corrupt or
        // binary file without newlines cannot exhaust process memory.
        let maxLineBytes = 64 * 1024 * 1024
        var skippingOversizedLine = false
        var oversizedStartConsumed: UInt64 = 0
        var oversizedSkippedBytes: UInt64 = 0
        var pending = Data()
        pending.reserveCapacity(64 * 1024)
        var consumed: UInt64 = 0
        // Bytes at the front of `pending` already known to hold no newline,
        // so a line spanning many chunks is not rescanned from its start.
        var scanned = 0
        var position = start
        while position < total {
            let chunk: Data?
            do {
                let toRead = Int(min(UInt64(64 * 1024), total - position))
                // FileHandle can also autorelease its backing NSData. Keep
                // the returned Data alive without retaining every old chunk.
                chunk = try autoreleasepool { try fh.read(upToCount: toRead) }
            } catch {
                break
            }
            guard let chunk, !chunk.isEmpty else { break }
            position += UInt64(chunk.count)
            if skippingOversizedLine {
                if let nl = chunk.firstIndex(of: 0x0a) {
                    let dropped = UInt64(chunk.distance(from: chunk.startIndex, to: nl) + 1)
                    consumed = oversizedStartConsumed + oversizedSkippedBytes + dropped
                    skippingOversizedLine = false
                    oversizedSkippedBytes = 0
                    let tail = chunk[chunk.index(after: nl)...]
                    if !tail.isEmpty { pending.append(tail) }
                    scanned = 0
                } else {
                    oversizedSkippedBytes += UInt64(chunk.count)
                    continue
                }
            } else {
                pending.append(chunk)
            }
            var lineStart = 0
            var searchFrom = scanned
            while let newline = pending[searchFrom...].firstIndex(of: 0x0a) {
                // Foundation parsing autoreleases per line; drain it here or a
                // multi-GB scan keeps every line's temporaries alive.
                autoreleasepool {
                    if let obj = try? JSONSerialization.jsonObject(
                        with: pending[lineStart..<newline]) as? [String: Any] {
                        body((offset: Int64(start + consumed) + Int64(lineStart), obj: obj))
                    }
                }
                lineStart = newline + 1
                searchFrom = lineStart
            }
            // Drop the completed lines once per chunk, not once per line.
            if lineStart > 0 {
                pending.removeSubrange(0..<lineStart)
                consumed += UInt64(lineStart)
            }
            if pending.count > maxLineBytes {
                oversizedStartConsumed = consumed
                oversizedSkippedBytes = UInt64(pending.count)
                pending.removeAll(keepingCapacity: false)
                skippingOversizedLine = true
                scanned = 0
            } else {
                scanned = pending.count
            }
        }
        if skippingOversizedLine {
            // An unterminated >64MB line stops at its start boundary so later
            // scans stay aligned when its newline arrives.
            return Int64(start + oversizedStartConsumed)
        }
        if !pending.isEmpty {
            autoreleasepool {
                if let obj = try? JSONSerialization.jsonObject(with: pending) as? [String: Any] {
                    body((offset: Int64(start + consumed), obj: obj))
                    consumed += UInt64(pending.count)
                }
            }
        }
        // A final complete line without a newline is consumable; malformed
        // unterminated data remains retryable.
        return Int64(start + consumed)
    }

    /// Whether a changed file only grew since the last scan, so parsing can
    /// resume at the stored cursor. Anything else replays from offset 0 and
    /// relies on event dedupe: a shrink (truncation can keep the inode), an
    /// in-place rewrite (same size, new mtime), a pending full-rescan marker,
    /// or a cursor left mid-line by a truncate + regrow between polls. Pass
    /// `checkLineBoundary: false` for formats whose cursor is not a newline.
    static func isAppendOnly(path: String, stat st: Stat,
                             previous prev: (size: Int64, mtime: Int64, identity: Int64, context: String?),
                             checkLineBoundary: Bool = true) -> Bool {
        prev.identity == st.identity
            && st.size > prev.size
            && prev.mtime != 0
            && !contextNeedsFullRescan(prev.context)
            && (!checkLineBoundary || prev.size == 0 || isLineBoundary(path: path, offset: prev.size))
    }

    /// True when `offset` rests on a JSONL line boundary: offset == 0, or
    /// the byte just before it is a newline (0x0A). Incremental parsers
    /// require this of their append-only cursor so a truncate-then-regrow
    /// that was never observed as a shrink (same inode, new file larger than
    /// the old cursor) is detected: the cursor then sits mid-line, which a
    /// genuine append can never produce, and the file is rescanned from 0.
    static func isLineBoundary(path: String, offset: Int64) -> Bool {
        guard offset > 0 else { return true }
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { fh.closeFile() }
        do {
            try fh.seek(toOffset: UInt64(offset - 1))
        } catch {
            return false
        }
        let byte = fh.readData(ofLength: 1)
        return byte.count == 1 && byte[byte.startIndex] == 0x0A
    }

    /// A truncate followed by a regrow can leave the inode unchanged and the
    /// new file larger than the last cursor. Persisting this marker in the
    /// parser context forces the next scan to reread the header from offset 0.
    static func contextNeedsFullRescan(_ context: String?) -> Bool {
        guard let context,
              let data = context.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (object["_full_rescan"] as? Bool) == true
    }

    static func contextWithFullRescan(_ context: String?, pending: Bool) -> String? {
        var object: [String: Any] = [:]
        if let context,
           let data = context.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = decoded
        }
        if pending {
            object["_full_rescan"] = true
        } else {
            object.removeValue(forKey: "_full_rescan")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Consecutive scans that made no progress on a file (e.g. a zstd frame
    /// boundary parked at a false magic that can never decompress). After 3
    /// stalled scans the parser forces a full rescan from offset 0.
    static func contextStallCount(_ context: String?) -> Int {
        guard let context,
              let data = context.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return 0 }
        return (object["_stall_count"] as? NSNumber)?.intValue ?? 0
    }

    static func contextWithStallCount(_ context: String?, count: Int) -> String? {
        var object: [String: Any] = [:]
        if let context,
           let data = context.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = decoded
        }
        if count > 0 {
            object["_stall_count"] = count
        } else {
            object.removeValue(forKey: "_stall_count")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private final class ISOFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter
        private let noFraction: ISO8601DateFormatter

        init() {
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.fractional = fractional
            let noFraction = ISO8601DateFormatter()
            noFraction.formatOptions = [.withInternetDateTime]
            self.noFraction = noFraction
        }

        func date(from string: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return fractional.date(from: string) ?? noFraction.date(from: string)
        }
    }

    private static let isoFormatters = ISOFormatterCache()

    static func parseISO(_ s: String) -> Int64? {
        guard let date = isoFormatters.date(from: s) else { return nil }
        return Int64(date.timeIntervalSince1970)
    }

    /// "…-Users-me-Projects-App" -> "App" (last path component, "-" = "/").
    /// Hyphens inside a directory name are indistinguishable from the path
    /// separator, so callers that have the real `cwd` should use `projectName`.
    static func lastComponentOfEncodedPath(_ s: String) -> String {
        let parts = s.split(separator: "-").map(String.init)
        guard let last = parts.last, !last.isEmpty else { return s }
        return last
    }

    /// Project label: the last path component of `cwd` when the transcript
    /// recorded one, otherwise the encoded directory name.
    static func projectName(cwd: String?, encodedDirectory: String) -> String {
        if let cwd {
            let last = (cwd as NSString).lastPathComponent
            if !last.isEmpty && last != "/" && last != "." { return last }
        }
        return lastComponentOfEncodedPath(encodedDirectory)
    }
}
