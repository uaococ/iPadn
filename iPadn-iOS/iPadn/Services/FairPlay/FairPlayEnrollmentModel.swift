import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Security)
import Security
#endif

/// Parsed FairPlay v2 enrollment model (`FPSENR2\0`, 4184 bytes) compatible with
/// `DrWhax/unfairplay` (`pkg/fairplay/current_sinf.go` & `pkg/recoverable/format.go`).
///
/// The raw key material (`aesKey`, `whitening`, `sbox`, `inverseSBox`) is kept only
/// in memory while performing SINF extraction/re-wrapping and is never logged or
/// written to metadata JSON.
struct FairPlayEnrollmentModel {
    static let expectedByteCount = 4184
    static let magic: [UInt8] = [0x46, 0x50, 0x53, 0x45, 0x4E, 0x52, 0x32, 0x00] // "FPSENR2\0"

    enum ValidationError: LocalizedError, Equatable {
        case invalidSize(Int)
        case unsupportedMagicOrVersion
        case invalidPermutation(Int)

        var errorDescription: String? {
            switch self {
            case .invalidSize(let count):
                return "模型文件大小无效（当前 \(count) 字节，需要 4184 字节的 FPSENR2 v2 模型）。"
            case .unsupportedMagicOrVersion:
                return "仅支持 unfairplay 生成的 FPSENR2（v2）账号注册模型文件。"
            case .invalidPermutation(let index):
                return "模型文件 S-box 置换表 #\(index) 校验失败，文件可能已损坏。"
            }
        }
    }

    let modelIdentity: [UInt8]   // 32 bytes [16..<48]
    let userID: UInt32           // little-endian [48..<52]
    let keyIndex: UInt32         // little-endian [52..<56]
    let aesKey: [UInt8]          // 16 bytes [56..<72]
    let whitening: [UInt8]       // 16 bytes [72..<88]
    let sbox: [UInt8]            // 16 * 256 = 4096 bytes [88..<4184]
    let inverseSBox: [UInt8]     // 16 * 256 = 4096 bytes precomputed inverse

    init(data: Data) throws {
        guard data.count == Self.expectedByteCount else {
            throw ValidationError.invalidSize(data.count)
        }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<8]) == Self.magic else {
            throw ValidationError.unsupportedMagicOrVersion
        }
        let version = Self.readLE32(bytes, at: 8)
        let declaredLength = Self.readLE32(bytes, at: 12)
        guard version == 2, declaredLength == UInt32(Self.expectedByteCount) else {
            throw ValidationError.unsupportedMagicOrVersion
        }

        let sboxSlice = Array(bytes[88..<4184])
        var inverse = [UInt8](repeating: 0, count: 16 * 256)
        for table in 0..<16 {
            var seen = [Bool](repeating: false, count: 256)
            let base = table * 256
            for input in 0..<256 {
                let mapped = Int(sboxSlice[base + input])
                if seen[mapped] {
                    throw ValidationError.invalidPermutation(table)
                }
                seen[mapped] = true
                inverse[base + mapped] = UInt8(input)
            }
        }

        self.modelIdentity = Array(bytes[16..<48])
        self.userID = Self.readLE32(bytes, at: 48)
        self.keyIndex = Self.readLE32(bytes, at: 52)
        self.aesKey = Array(bytes[56..<72])
        self.whitening = Array(bytes[72..<88])
        self.sbox = sboxSlice
        self.inverseSBox = inverse
    }

    var userIDHex: String {
        String(format: "%08X", userID)
    }

    var identityFingerprint: String {
        modelIdentity.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    func decodeByte(_ value: UInt8, at index: Int) -> UInt8 {
        let pos = index & 15
        let xored = Int(value ^ whitening[pos])
        return sbox[pos * 256 + xored]
    }

    func encodeByte(_ value: UInt8, at index: Int) -> UInt8 {
        let pos = index & 15
        return inverseSBox[pos * 256 + Int(value)] ^ whitening[pos]
    }

    static func readLE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

/// Persisted metadata for an imported `FPSENR2` model (never stores secret key bytes).
struct FairPlayModelRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    var label: String
    let userID: UInt32
    let keyIndex: UInt32
    let identityFingerprint: String
    let filename: String
    let importedAt: Date

    var userIDHex: String {
        String(format: "%08X", userID)
    }

    var selectorSummary: String {
        "User 0x\(userIDHex) · Key #\(keyIndex)"
    }
}

#if canImport(Combine)
/// Manages imported `FPSENR2` models in an app-private, backup-excluded directory.
@MainActor
final class FairPlayModelStore: ObservableObject {
    static let shared = FairPlayModelStore()

    @Published private(set) var models: [FairPlayModelRecord] = []

    private let directory: URL
    private let indexURL: URL

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FairPlayModels", isDirectory: true)
        self.directory = base
        self.indexURL = base.appendingPathComponent("models.json")
        reload()
    }

    func reload() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([FairPlayModelRecord].self, from: data) else {
            models = []
            return
        }
        let fm = FileManager.default
        let valid = decoded.filter { record in
            guard let url = safeFileURL(for: record) else { return false }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return fm.fileExists(atPath: url.path) && values?.isSymbolicLink != true && values?.isRegularFile == true
        }
        models = valid.sorted {
            $0.importedAt.timeIntervalSinceReferenceDate > $1.importedAt.timeIntervalSinceReferenceDate
        }
    }

    private func safeFileURL(for record: FairPlayModelRecord) -> URL? {
        let name = record.filename
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0") else {
            return nil
        }
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let candidate = directory.appendingPathComponent(name)
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(prefix), candidate.lastPathComponent == name else { return nil }
        return candidate
    }

    func fileURL(for record: FairPlayModelRecord) -> URL {
        safeFileURL(for: record) ?? directory.appendingPathComponent(UUID().uuidString + ".invalid")
    }

    func loadModel(_ record: FairPlayModelRecord) throws -> FairPlayEnrollmentModel {
        guard let url = safeFileURL(for: record) else {
            throw FairPlayEnrollmentModel.ValidationError.invalidSize(0)
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw FairPlayEnrollmentModel.ValidationError.invalidSize(0)
        }
        let limit = FairPlayEnrollmentModel.expectedByteCount
        if let fileSize = values.fileSize, fileSize != limit {
            throw FairPlayEnrollmentModel.ValidationError.invalidSize(fileSize)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        return try FairPlayEnrollmentModel(data: data)
    }

    func matchingModel(userID: UInt32, keyIndex: UInt32) -> FairPlayModelRecord? {
        models.first { $0.userID == userID && $0.keyIndex == keyIndex }
    }

    @discardableResult
    func importModel(data: Data, label: String) throws -> FairPlayModelRecord {
        let parsed = try FairPlayEnrollmentModel(data: data)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        excludeFromBackup(directory)

        let cleanedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = cleanedLabel.isEmpty ? "Account 0x\(parsed.userIDHex)" : cleanedLabel

        // Replace an existing model for the exact same (userID, keyIndex) selector to avoid ambiguity.
        if let existing = models.first(where: { $0.userID == parsed.userID && $0.keyIndex == parsed.keyIndex }),
           let dest = safeFileURL(for: existing) {
            let previousData = try? Data(contentsOf: dest)
            let previousModels = models
            try writeProtected(data, to: dest)
            let updated = FairPlayModelRecord(
                id: existing.id,
                label: finalLabel,
                userID: parsed.userID,
                keyIndex: parsed.keyIndex,
                identityFingerprint: parsed.identityFingerprint,
                filename: existing.filename,
                importedAt: Date()
            )
            var next = models
            next.removeAll { $0.id == existing.id }
            next.insert(updated, at: 0)
            do {
                try saveIndex(next)
                models = next
            } catch {
                if let previousData { try? writeProtected(previousData, to: dest) }
                models = previousModels
                throw error
            }
            return updated
        }

        let id = UUID()
        let filename = "\(id.uuidString).bin"
        let dest = directory.appendingPathComponent(filename)
        try writeProtected(data, to: dest)
        let record = FairPlayModelRecord(
            id: id,
            label: finalLabel,
            userID: parsed.userID,
            keyIndex: parsed.keyIndex,
            identityFingerprint: parsed.identityFingerprint,
            filename: filename,
            importedAt: Date()
        )
        var next = models
        next.insert(record, at: 0)
        do {
            try saveIndex(next)
            models = next
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
        return record
    }

    func rename(_ record: FairPlayModelRecord, to newLabel: String) throws {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = models.firstIndex(where: { $0.id == record.id }) else { return }
        var next = models
        next[index].label = trimmed
        try saveIndex(next)
        models = next
    }

    func remove(_ record: FairPlayModelRecord) throws {
        let next = models.filter { $0.id != record.id }
        try saveIndex(next)
        models = next
        if let url = safeFileURL(for: record), FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func writeProtected(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
        excludeFromBackup(url)
    }

    private func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    private func saveIndex(_ list: [FairPlayModelRecord]? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(list ?? models)
        try writeProtected(data, to: indexURL)
    }
}
#endif

// MARK: - Low-level Crypto Primitives (Hardware CommonCrypto/CryptoKit on iOS; pure-Swift fallback for Linux CLI tests)

enum FairPlayCrypto {
    enum CryptoError: Error, Equatable {
        case invalidGeometry
        case cipherFailed(Int32)
    }

    static func randomBytes(count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        if SecRandomCopyBytes(kSecRandomDefault, count, &out) == errSecSuccess {
            return out
        }
        #endif
        var rng = SystemRandomNumberGenerator()
        for i in 0..<count { out[i] = UInt8.random(in: 0...255, using: &rng) }
        return out
    }

    static func aes128CBC(input: [UInt8], key: [UInt8], iv: [UInt8], encrypt: Bool) throws -> [UInt8] {
        guard key.count == 16, iv.count == 16, !input.isEmpty, input.count % 16 == 0 else {
            throw CryptoError.invalidGeometry
        }
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let op = CCOperation(encrypt ? kCCEncrypt : kCCDecrypt)
        let status = CCCrypt(
            op,
            CCAlgorithm(kCCAlgorithmAES128),
            CCOptions(0), // No padding: exact multiple of 16 bytes
            key, key.count,
            iv,
            input, input.count,
            &out, out.count,
            &moved
        )
        guard status == kCCSuccess, moved == input.count else {
            throw CryptoError.cipherFailed(Int32(status))
        }
        return out
        #else
        return PureAES128.cbc(input: input, key: key, iv: iv, encrypt: encrypt)
        #endif
    }

    /// Legacy FairPlay SINF `privateRecordIV` requires MD5(name_cstr || iviv).
    static func md5(_ bytes: [UInt8]) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(Insecure.MD5.hash(data: bytes))
        #else
        return PureMD5.hash(bytes)
        #endif
    }

    static func sha256Hex(_ bytes: [UInt8]) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        return PureSHA256.hashHex(bytes)
        #endif
    }
}

#if !canImport(CommonCrypto)
/// Pure-Swift FIPS-197 AES-128-CBC (compiled ONLY on non-Apple platforms for headless `swiftc` unit tests).
private enum PureAES128 {
    private static let sbox: [UInt8] = [
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
    ]
    private static let invSbox: [UInt8] = {
        var inv = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 { inv[Int(sbox[i])] = UInt8(i) }
        return inv
    }()
    private static let rcon: [UInt8] = [0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36]

    private static func xtime(_ a: UInt8) -> UInt8 { (a << 1) ^ ((a & 0x80) != 0 ? 0x1b : 0) }
    private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var r: UInt8 = 0, aa = a, bb = b
        for _ in 0..<8 {
            if (bb & 1) != 0 { r ^= aa }
            aa = xtime(aa); bb >>= 1
        }
        return r
    }

    private static func expandKey(_ key: [UInt8]) -> [UInt8] {
        var w = key
        w.reserveCapacity(176)
        for round in 0..<10 {
            let i = w.count
            var t = [w[i-4], w[i-3], w[i-2], w[i-1]]
            t = [sbox[Int(t[1])] ^ rcon[round], sbox[Int(t[2])], sbox[Int(t[3])], sbox[Int(t[0])]]
            for j in 0..<4 { w.append(w[i - 16 + j] ^ t[j]) }
            for _ in 1..<4 {
                let k = w.count
                for j in 0..<4 { w.append(w[k - 16 + j] ^ w[k - 4 + j]) }
            }
        }
        return w
    }

    private static func encryptBlock(_ block: [UInt8], _ rk: [UInt8]) -> [UInt8] {
        var s = block
        for i in 0..<16 { s[i] ^= rk[i] }
        for r in 1...10 {
            for i in 0..<16 { s[i] = sbox[Int(s[i])] }
            s = [s[0],s[5],s[10],s[15], s[4],s[9],s[14],s[3], s[8],s[13],s[2],s[7], s[12],s[1],s[6],s[11]]
            if r < 10 {
                for c in 0..<4 {
                    let o = c * 4
                    let (a0, a1, a2, a3) = (s[o], s[o+1], s[o+2], s[o+3])
                    let t = a0 ^ a1 ^ a2 ^ a3
                    s[o]   = a0 ^ t ^ xtime(a0 ^ a1)
                    s[o+1] = a1 ^ t ^ xtime(a1 ^ a2)
                    s[o+2] = a2 ^ t ^ xtime(a2 ^ a3)
                    s[o+3] = a3 ^ t ^ xtime(a3 ^ a0)
                }
            }
            for i in 0..<16 { s[i] ^= rk[r * 16 + i] }
        }
        return s
    }

    private static func decryptBlock(_ block: [UInt8], _ rk: [UInt8]) -> [UInt8] {
        var s = block
        for i in 0..<16 { s[i] ^= rk[160 + i] }
        for r in stride(from: 9, through: 0, by: -1) {
            s = [s[0],s[13],s[10],s[7], s[4],s[1],s[14],s[11], s[8],s[5],s[2],s[15], s[12],s[9],s[6],s[3]]
            for i in 0..<16 { s[i] = invSbox[Int(s[i])] }
            for i in 0..<16 { s[i] ^= rk[r * 16 + i] }
            if r > 0 {
                for c in 0..<4 {
                    let o = c * 4
                    let (a0, a1, a2, a3) = (s[o], s[o+1], s[o+2], s[o+3])
                    s[o]   = mul(a0, 14) ^ mul(a1, 11) ^ mul(a2, 13) ^ mul(a3, 9)
                    s[o+1] = mul(a0, 9)  ^ mul(a1, 14) ^ mul(a2, 11) ^ mul(a3, 13)
                    s[o+2] = mul(a0, 13) ^ mul(a1, 9)  ^ mul(a2, 14) ^ mul(a3, 11)
                    s[o+3] = mul(a0, 11) ^ mul(a1, 13) ^ mul(a2, 9)  ^ mul(a3, 14)
                }
            }
        }
        return s
    }

    static func cbc(input: [UInt8], key: [UInt8], iv: [UInt8], encrypt: Bool) -> [UInt8] {
        let rk = expandKey(key)
        var out = [UInt8]()
        out.reserveCapacity(input.count)
        var prev = iv
        for off in stride(from: 0, to: input.count, by: 16) {
            let chunk = Array(input[off..<(off + 16)])
            if encrypt {
                var xored = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 { xored[i] = chunk[i] ^ prev[i] }
                let enc = encryptBlock(xored, rk)
                out.append(contentsOf: enc)
                prev = enc
            } else {
                let dec = decryptBlock(chunk, rk)
                var plain = [UInt8](repeating: 0, count: 16)
                for i in 0..<16 { plain[i] = dec[i] ^ prev[i] }
                out.append(contentsOf: plain)
                prev = chunk
            }
        }
        return out
    }
}
#endif

#if !canImport(CryptoKit)
/// Pure-Swift RFC 1321 MD5 & FIPS 180-4 SHA-256 (compiled ONLY on non-Apple platforms for headless unit tests).
private enum PureMD5 {
    private static let shifts: [UInt32] = [
        7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
        5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
        6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21
    ]
    private static let table: [UInt32] = [
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
        0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
        0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
        0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391
    ]

    static func hash(_ message: [UInt8]) -> [UInt8] {
        var msg = message
        let bitLen = UInt64(msg.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for shift in stride(from: 0, to: 64, by: 8) { msg.append(UInt8(truncatingIfNeeded: bitLen >> shift)) }
        var a0: UInt32 = 0x67452301, b0: UInt32 = 0xefcdab89, c0: UInt32 = 0x98badcfe, d0: UInt32 = 0x10325476
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            var m = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let o = chunk + j * 4
                m[j] = UInt32(msg[o]) | (UInt32(msg[o+1]) << 8) | (UInt32(msg[o+2]) << 16) | (UInt32(msg[o+3]) << 24)
            }
            var a = a0, b = b0, c = c0, d = d0
            for i in 0..<64 {
                let f: UInt32, g: Int
                if i < 16 { f = (b & c) | ((~b) & d); g = i }
                else if i < 32 { f = (d & b) | ((~d) & c); g = (5 * i + 1) % 16 }
                else if i < 48 { f = b ^ c ^ d; g = (3 * i + 5) % 16 }
                else { f = c ^ (b | (~d)); g = (7 * i) % 16 }
                let sum = a &+ f &+ table[i] &+ m[g]
                let s = shifts[i]
                let rot = (sum << s) | (sum >> (32 - s))
                a = d; d = c; c = b; b = b &+ rot
            }
            a0 = a0 &+ a; b0 = b0 &+ b; c0 = c0 &+ c; d0 = d0 &+ d
        }
        var out = [UInt8]()
        for v in [a0, b0, c0, d0] {
            for s in stride(from: 0, to: 32, by: 8) { out.append(UInt8(truncatingIfNeeded: v >> s)) }
        }
        return out
    }
}

private enum PureSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
    ]
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    static func hashHex(_ message: [UInt8]) -> String {
        var msg = message
        let bitLen = UInt64(msg.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { msg.append(UInt8(truncatingIfNeeded: bitLen >> shift)) }
        var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for j in 0..<16 {
                let o = chunk + j * 4
                w[j] = (UInt32(msg[o]) << 24) | (UInt32(msg[o+1]) << 16) | (UInt32(msg[o+2]) << 8) | UInt32(msg[o+3])
            }
            for j in 16..<64 {
                let s0 = rotr(w[j-15], 7) ^ rotr(w[j-15], 18) ^ (w[j-15] >> 3)
                let s1 = rotr(w[j-2], 17) ^ rotr(w[j-2], 19) ^ (w[j-2] >> 10)
                w[j] = w[j-16] &+ s0 &+ w[j-7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for j in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let t1 = hh &+ s1 &+ ch &+ k[j] &+ w[j]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
#endif
