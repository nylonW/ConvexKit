import Foundation

/// Persists last-known query results across app launches for instant cold-start
/// rendering before the WebSocket connects.
///
/// Implementations must be safe to call from any thread.
public protocol ConvexSnapshotStore: Sendable {
    /// Returns the raw snapshot bytes previously saved for `key`, or `nil`.
    func load(forKey key: String) -> Data?

    /// Saves `data` under `key` (optionally debounced/asynchronous).
    func save(_ data: Data, forKey key: String)

    /// Removes the snapshot stored under `key`, if any.
    func remove(forKey key: String)

    /// Removes snapshots stored in `namespace`, or every snapshot when
    /// `namespace` is `nil`.
    func removeAll(inNamespace namespace: String?)
}

/// A disk-backed ``ConvexSnapshotStore`` with LRU eviction, total byte cap,
/// debounced background writes, and optional namespace isolation.
public final class DiskSnapshotStore: ConvexSnapshotStore, @unchecked Sendable {
    private struct Metadata: Codable {
        var entries: [String: Entry] = [:]
    }

    private struct Entry: Codable {
        var fileName: String
        var namespace: String
        var byteCount: Int
        var lastAccess: UInt64
    }

    private let directory: URL
    private let metadataURL: URL
    private let maxEntries: Int
    private let maxTotalBytes: Int
    private let writeDebounce: Duration

    private let lock = NSLock()
    /// Serializes all disk I/O in `flush()` so concurrent flushes never write
    /// files or `index.json` out of order. Lock order is strictly `ioLock` -> `lock`.
    private let ioLock = NSLock()
    private var metadata: Metadata
    private var metadataDirty = false
    private var accessCounter: UInt64 = 0
    /// Latest in-memory bytes for keys whose writes are still pending or recently read.
    private var memoryCache: [String: Data] = [:]
    /// Pending writes coalesced until the debounce timer fires.
    private var pendingWrites: [String: Data] = [:]
    /// Pending deletions queued before the next flush.
    private var pendingRemovals: Set<String> = []
    private var flushTask: Task<Void, Never>?

    /// Creates a disk-backed snapshot store at `directory`.
    ///
    /// If `directory` is `nil`, stores files in a `ConvexKitSnapshots` folder
    /// inside the system caches directory.
    public init(
        directory: URL? = nil,
        maxEntries: Int = 200,
        maxTotalBytes: Int = 10 * 1024 * 1024,
        writeDebounce: Duration = .milliseconds(250)
    ) {
        let base =
            directory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.directory = directory != nil ? base : base.appendingPathComponent("ConvexKitSnapshots", isDirectory: true)
        self.metadataURL = self.directory.appendingPathComponent("index.json", isDirectory: false)
        self.maxEntries = max(1, maxEntries)
        self.maxTotalBytes = max(1024, maxTotalBytes)
        self.writeDebounce = writeDebounce

        var loaded = Metadata()
        if let data = try? Data(contentsOf: self.metadataURL),
            let decoded = try? JSONDecoder().decode(Metadata.self, from: data)
        {
            loaded = decoded
        }
        self.metadata = loaded
        self.accessCounter = loaded.entries.values.map(\.lastAccess).max() ?? 0
    }

    deinit {
        flushTask?.cancel()
    }

    public func load(forKey key: String) -> Data? {
        lock.withLock {
            if let cached = memoryCache[key] {
                touchLocked(key: key)
                return cached
            }
            guard let entry = metadata.entries[key] else { return nil }
            let fileURL = directory.appendingPathComponent(entry.fileName, isDirectory: false)
            guard let data = try? Data(contentsOf: fileURL) else {
                metadata.entries.removeValue(forKey: key)
                return nil
            }
            memoryCache[key] = data
            touchLocked(key: key)
            return data
        }
    }

    public func save(_ data: Data, forKey key: String) {
        // Ignore single snapshots larger than the total store budget.
        guard data.count <= maxTotalBytes else { return }
        lock.withLock {
            memoryCache[key] = data
            pendingWrites[key] = data
            let ns = Self.namespacePrefix(of: key)
            accessCounter += 1
            let fileName = metadata.entries[key]?.fileName ?? "\(SHA256.hex(Data(key.utf8))).snap"
            pendingRemovals.remove(fileName)
            metadata.entries[key] = Entry(
                fileName: fileName,
                namespace: ns,
                byteCount: data.count,
                lastAccess: accessCounter
            )
            metadataDirty = true
            evictLocked()
            scheduleFlushLocked()
        }
    }

    public func remove(forKey key: String) {
        lock.withLock {
            memoryCache.removeValue(forKey: key)
            pendingWrites.removeValue(forKey: key)
            if let entry = metadata.entries.removeValue(forKey: key) {
                pendingRemovals.insert(entry.fileName)
                metadataDirty = true
            }
            scheduleFlushLocked()
        }
    }

    public func removeAll(inNamespace namespace: String?) {
        lock.withLock {
            if let namespace {
                let prefix = "\(namespace)::"
                let matchingKeys = metadata.entries.keys.filter { $0.hasPrefix(prefix) }
                for key in matchingKeys {
                    memoryCache.removeValue(forKey: key)
                    pendingWrites.removeValue(forKey: key)
                    if let entry = metadata.entries.removeValue(forKey: key) {
                        pendingRemovals.insert(entry.fileName)
                        metadataDirty = true
                    }
                }
            } else {
                for entry in metadata.entries.values {
                    pendingRemovals.insert(entry.fileName)
                    metadataDirty = true
                }
                metadata.entries.removeAll()
                memoryCache.removeAll()
                pendingWrites.removeAll()
            }
            scheduleFlushLocked()
        }
    }

    /// Immediately writes all pending changes to disk.
    public func flush() {
        ioLock.withLock {
            let (writes, removals, snapshotMetadata, shouldWriteMetadata): (
                [String: (fileName: String, data: Data)], Set<String>, Metadata, Bool
            ) = lock.withLock {
                flushTask?.cancel()
                flushTask = nil
                var resolvedWrites: [String: (String, Data)] = [:]
                for (key, data) in pendingWrites {
                    if let entry = metadata.entries[key] {
                        resolvedWrites[key] = (entry.fileName, data)
                    }
                }
                let removals = pendingRemovals
                let dirty = metadataDirty || !resolvedWrites.isEmpty || !removals.isEmpty
                pendingWrites.removeAll()
                pendingRemovals.removeAll()
                metadataDirty = false
                return (resolvedWrites, removals, metadata, dirty)
            }

            guard shouldWriteMetadata else { return }

            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

            for fileName in removals {
                let url = directory.appendingPathComponent(fileName, isDirectory: false)
                try? fm.removeItem(at: url)
            }
            for (_, item) in writes {
                let url = directory.appendingPathComponent(item.fileName, isDirectory: false)
                try? item.data.write(to: url, options: .atomic)
            }
            if let encoded = try? JSONEncoder().encode(snapshotMetadata) {
                try? encoded.write(to: metadataURL, options: .atomic)
            }
        }
    }

    private func touchLocked(key: String) {
        guard var entry = metadata.entries[key] else { return }
        accessCounter += 1
        entry.lastAccess = accessCounter
        metadata.entries[key] = entry
        metadataDirty = true
    }

    private func evictLocked() {
        var totalBytes = metadata.entries.values.reduce(0) { $0 + $1.byteCount }
        guard metadata.entries.count > maxEntries || totalBytes > maxTotalBytes else { return }
        let sorted = metadata.entries.sorted { $0.value.lastAccess < $1.value.lastAccess }
        for (key, entry) in sorted {
            if metadata.entries.count <= maxEntries && totalBytes <= maxTotalBytes {
                break
            }
            metadata.entries.removeValue(forKey: key)
            memoryCache.removeValue(forKey: key)
            pendingWrites.removeValue(forKey: key)
            pendingRemovals.insert(entry.fileName)
            totalBytes -= entry.byteCount
        }
    }

    private func scheduleFlushLocked() {
        guard flushTask == nil else { return }
        let delay = writeDebounce
        flushTask = Task.detached(priority: .utility) { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private static func namespacePrefix(of key: String) -> String {
        guard let range = key.range(of: "::") else { return "" }
        return String(key[..<range.lowerBound])
    }
}

/// Lossless wire representation of a ``ConvexValue`` for disk snapshots.
///
/// Unlike plain JSON, this preserves `int64`, `bytes`, and non-finite `Double`
/// values (`NaN`, `±Infinity`) across app launches.
enum SnapshotCodec {
    private enum WireValue: Codable {
        case null
        case int64(Int64)
        case float64Bits(UInt64)
        case bool(Bool)
        case string(String)
        case bytes(Data)
        case array([WireValue])
        case object([String: WireValue])

        init(_ value: ConvexValue) {
            switch value {
            case .null: self = .null
            case .int64(let v): self = .int64(v)
            case .float64(let v): self = .float64Bits(v.bitPattern)
            case .bool(let v): self = .bool(v)
            case .string(let v): self = .string(v)
            case .bytes(let v): self = .bytes(v)
            case .array(let v): self = .array(v.map(WireValue.init))
            case .object(let v): self = .object(v.mapValues(WireValue.init))
            }
        }

        var convexValue: ConvexValue {
            switch self {
            case .null: .null
            case .int64(let v): .int64(v)
            case .float64Bits(let bits): .float64(Double(bitPattern: bits))
            case .bool(let v): .bool(v)
            case .string(let v): .string(v)
            case .bytes(let v): .bytes(v)
            case .array(let v): .array(v.map(\.convexValue))
            case .object(let v): .object(v.mapValues(\.convexValue))
            }
        }
    }

    static func encode(_ value: ConvexValue) -> Data? {
        try? JSONEncoder().encode(WireValue(value))
    }

    static func decode(_ data: Data) -> ConvexValue? {
        (try? JSONDecoder().decode(WireValue.self, from: data))?.convexValue
    }

    /// Canonical, deterministic snapshot key for `(namespace, queryName, args)`.
    static func snapshotKey(namespace: String, name: String, args: [String: ConvexValue]) -> String {
        let canonicalArgs = canonicalString(for: .object(args))
        let digest = SHA256.hex(Data("\(name)\0\(canonicalArgs)".utf8))
        return "\(namespace)::\(digest)"
    }

    private static func canonicalString(for value: ConvexValue) -> String {
        switch value {
        case .null:
            return "n"
        case .int64(let v):
            return "i:\(v)"
        case .float64(let v):
            return "f:\(v.bitPattern)"
        case .bool(let v):
            return v ? "b:1" : "b:0"
        case .string(let v):
            return "s:\(v.utf8.count):\(v)"
        case .bytes(let v):
            return "d:\(v.base64EncodedString())"
        case .array(let values):
            return "a[\(values.map(canonicalString).joined(separator: ","))]"
        case .object(let fields):
            let pairs = fields.keys.sorted().map { key in
                "\(key.utf8.count):\(key)=\(canonicalString(for: fields[key]!))"
            }
            return "o{\(pairs.joined(separator: ","))}"
        }
    }
}

/// Minimal pure-Swift SHA-256 (FIPS 180-4) so snapshot filenames are stable and
/// cross-platform without requiring CryptoKit on Linux.
enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func hex(_ input: Data) -> String {
        var bytes = [UInt8](input)
        let bitLength = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: bitLength >> shift))
        }

        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] =
                    (UInt32(bytes[j]) << 24)
                    | (UInt32(bytes[j + 1]) << 16)
                    | (UInt32(bytes[j + 2]) << 8)
                    | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rightRotate(w[i - 15], by: 7) ^ rightRotate(w[i - 15], by: 18) ^ (w[i - 15] >> 3)
                let s1 = rightRotate(w[i - 2], by: 17) ^ rightRotate(w[i - 2], by: 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4
            var f = h5
            var g = h6
            var h = h7

            for i in 0..<64 {
                let s1 = rightRotate(e, by: 6) ^ rightRotate(e, by: 11) ^ rightRotate(e, by: 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rightRotate(a, by: 2) ^ rightRotate(a, by: 13) ^ rightRotate(a, by: 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            h5 = h5 &+ f
            h6 = h6 &+ g
            h7 = h7 &+ h
        }

        let words = [h0, h1, h2, h3, h4, h5, h6, h7]
        let digits = Array("0123456789abcdef")
        var out = ""
        out.reserveCapacity(64)
        for word in words {
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(digits[Int((word >> shift) & 0xf)])
            }
        }
        return out
    }

    private static func rightRotate(_ value: UInt32, by bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }
}
