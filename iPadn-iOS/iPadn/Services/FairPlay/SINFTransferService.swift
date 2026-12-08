import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

/// FairPlay SINF account selector (`schi.user` + `schi.key `).
struct SINFSelector: Equatable, Hashable, Sendable {
    let userID: UInt32
    let keyIndex: UInt32

    var userIDHex: String {
        String(format: "%08X", userID)
    }

    var summary: String {
        "User 0x\(userIDHex) · Key #\(keyIndex)"
    }
}

struct SINFRights: Equatable, Sendable {
    let veID: UInt32
    let plat: UInt32
    let aver: UInt32
    let sing: UInt32
    let song: UInt32
    let tool: UInt32
    let medi: UInt32
    let mode: UInt32
}

/// Account-neutral application key material extracted from a source SINF,
/// matching `DrWhax/unfairplay` PR #32 (`pkg/recoverable/metadata.go`).
struct SINFApplicationMetadata: Equatable {
    static let schema = "unfairplay-sinf-recovery-v2"
    static let expectedFormat: [UInt8] = Array("game".utf8)
    static let expectedScheme: [UInt8] = [0, 0, 0, 0, 0x69, 0x74, 0x75, 0x6E, 0, 0, 0, 0] // "\0\0\0\0itun\0\0\0\0"

    let rights: SINFRights
    let rightsTail: [UInt8]     // 8 or 16 bytes (e.g. hi32)
    var contentKey: [UInt8]     // 16-byte appkey
    var privateIV: [UInt8]      // 16-byte private IV
    let format: [UInt8]         // 4 bytes ("game")
    let scheme: [UInt8]         // 12 bytes ("\0\0\0\0itun\0\0\0\0")
    let logicalKeySHA256: String

    mutating func clearSecrets() {
        for i in contentKey.indices { contentKey[i] = 0 }
        for i in privateIV.indices { privateIV[i] = 0 }
    }

    func serializedRights() -> [UInt8] {
        let tags = ["veID", "plat", "aver", "tran", "sing", "song", "tool", "medi", "mode"]
        // Transaction ID (`tran`) is zeroed to strip source purchase attribution.
        let values: [UInt32] = [
            rights.veID, rights.plat, rights.aver, 0,
            rights.sing, rights.song, rights.tool, rights.medi, rights.mode
        ]
        var out = [UInt8]()
        out.reserveCapacity(72 + rightsTail.count)
        for (tag, val) in zip(tags, values) {
            out.append(contentsOf: tag.utf8)
            out.append(contentsOf: SINFTransferCore.be32Bytes(val))
        }
        out.append(contentsOf: rightsTail)
        return out
    }
}

/// Pure cryptographic SINF extraction and re-wrapping engine ported from
/// `DrWhax/unfairplay` PR #32 (`pkg/recoverable/{format,source,metadata,private_header}.go`).
enum SINFTransferCore {
    static let maxSINFBytes = 4096
    static let privateRecordHeader: [UInt8] = [
        0x69, 0x74, 0x75, 0x6E, 0, 0, 0, 12,
        0x76, 0x65, 0x72, 0x73, 0, 0, 0, 1
    ] // "itun\0\0\0\x0cvers\0\0\0\x01"

    enum Failure: LocalizedError, Equatable {
        case oversizedSINF
        case malformedAtom(String)
        case unsupportedLayout(String)
        case modelSelectorMismatch(expected: SINFSelector, actual: SINFSelector)
        case invalidPrivateHeader
        case privateFieldMismatch(String)
        case verificationFailed(String)
        case sameAccountModel

        var errorDescription: String? {
            switch self {
            case .oversizedSINF:
                return "源 SINF 授权文件超过 4096 字节上限。"
            case .malformedAtom(let detail):
                return "SINF 授权结构无效（\(detail)）。"
            case .unsupportedLayout(let detail):
                return "暂不支持此 SINF 授权格式（\(detail)）。"
            case .modelSelectorMismatch(let expected, let actual):
                return "源模型与当前 IPA 不匹配：IPA 需要 \(expected.summary)，但选中的源模型为 \(actual.summary)。"
            case .invalidPrivateHeader:
                return "源模型无法解开此 IPA 的 SINF 授权头（请确认选择了正确的源账号 FPSENR2 模型）。"
            case .privateFieldMismatch(let detail):
                return "SINF 私密记录校验未通过（\(detail)）。"
            case .verificationFailed(let detail):
                return "目标 SINF 自校验失败（\(detail)）。"
            case .sameAccountModel:
                return "源账号模型与目标账号模型相同，无需转移。"
            }
        }
    }

    struct Atom {
        let name: String
        let start: Int
        let end: Int
        var length: Int { end - start }
    }

    // MARK: - Atom parsing

    static func parseAtoms(_ bytes: [UInt8], start: Int, end: Int) throws -> [Atom] {
        var cursor = start
        var out: [Atom] = []
        var seen = Set<String>()
        while cursor < end {
            guard cursor >= 0, end <= bytes.count, end - cursor >= 8 else {
                throw Failure.malformedAtom("atom bounds")
            }
            let size = Int(readBE32(bytes, at: cursor))
            guard size >= 8, size <= end - cursor else {
                throw Failure.malformedAtom("atom length")
            }
            let tagBytes = bytes[(cursor + 4)..<(cursor + 8)]
            let name = String(bytes: tagBytes, encoding: .isoLatin1) ?? ""
            guard seen.insert(name).inserted else {
                throw Failure.malformedAtom("duplicate \(name)")
            }
            out.append(Atom(name: name, start: cursor + 8, end: cursor + size))
            cursor += size
        }
        return out
    }

    static func makeAtom(_ name: String, payload: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(8 + payload.count)
        out.append(contentsOf: be32Bytes(UInt32(8 + payload.count)))
        out.append(contentsOf: name.utf8.prefix(4))
        out.append(contentsOf: payload)
        return out
    }

    static func parseSelector(sinf data: Data) throws -> SINFSelector {
        guard data.count <= maxSINFBytes else { throw Failure.oversizedSINF }
        let bytes = [UInt8](data)
        let (_, schiMap) = try parseSINFStructure(bytes)
        guard let userAtom = schiMap["user"], userAtom.length == 4,
              let keyAtom = schiMap["key "], keyAtom.length == 4 else {
            throw Failure.unsupportedLayout("selector geometry")
        }
        return SINFSelector(
            userID: readBE32(bytes, at: userAtom.start),
            keyIndex: readBE32(bytes, at: keyAtom.start)
        )
    }

    private static func parseSINFStructure(_ bytes: [UInt8]) throws -> (outer: [Atom], schi: [String: Atom]) {
        let root = try parseAtoms(bytes, start: 0, end: bytes.count)
        guard root.count == 1, root[0].name == "sinf" else {
            throw Failure.malformedAtom("missing sinf root")
        }
        let outer = try parseAtoms(bytes, start: root[0].start, end: root[0].end)
        let expectedOuter = ["frma", "schm", "schi", "sign"]
        guard outer.count == 4, zip(outer, expectedOuter).allSatisfy({ $0.0.name == $0.1 }) else {
            throw Failure.unsupportedLayout("outer atom ordering")
        }
        guard outer[3].length == 128 else {
            throw Failure.unsupportedLayout("signature length")
        }
        let schiAtoms = try parseAtoms(bytes, start: outer[2].start, end: outer[2].end)
        var map: [String: Atom] = [:]
        for atom in schiAtoms { map[atom.name] = atom }
        return (outer, map)
    }

    private static func privateRecordIV(bytes: [UInt8], schi: [String: Atom]) throws -> [UInt8] {
        guard let nameAtom = schi["name"], nameAtom.length == 256,
              let ivAtom = schi["iviv"], ivAtom.length == 16 else {
            throw Failure.unsupportedLayout("private record IV geometry")
        }
        var namePrefix: [UInt8] = []
        for idx in nameAtom.start..<nameAtom.end {
            let b = bytes[idx]
            if b == 0 { break }
            namePrefix.append(b)
        }
        var input = namePrefix
        input.append(contentsOf: bytes[ivAtom.start..<ivAtom.end])
        return FairPlayCrypto.md5(input)
    }

    static func validatePrivateRecordHeader(bytes: [UInt8], model: FairPlayEnrollmentModel, schi: [String: Atom]) throws {
        guard let privAtom = schi["priv"], privAtom.length >= 16 else {
            throw Failure.unsupportedLayout("truncated priv atom")
        }
        let iv = try privateRecordIV(bytes: bytes, schi: schi)
        var raw = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            raw[i] = model.decodeByte(bytes[privAtom.start + i], at: i)
        }
        let plain: [UInt8]
        do {
            plain = try FairPlayCrypto.aes128CBC(input: raw, key: model.aesKey, iv: iv, encrypt: false)
        } catch {
            throw Failure.invalidPrivateHeader
        }
        guard plain == privateRecordHeader else {
            throw Failure.invalidPrivateHeader
        }
    }

    static func logicalKey(fromInnerKey appKey: [UInt8]) -> [UInt8] {
        var logical = [UInt8](repeating: 0, count: 16)
        for i in 0..<4 {
            let word = readBE32(appKey, at: i * 4)
            let transformed = word &+ (UInt32(i + 13) &* 0xA6B13D89)
            logical[i * 4 + 0] = UInt8(truncatingIfNeeded: transformed)
            logical[i * 4 + 1] = UInt8(truncatingIfNeeded: transformed >> 8)
            logical[i * 4 + 2] = UInt8(truncatingIfNeeded: transformed >> 16)
            logical[i * 4 + 3] = UInt8(truncatingIfNeeded: transformed >> 24)
        }
        return logical
    }

    // MARK: - Extract metadata from source SINF

    static func extractMetadata(sinf data: Data, model: FairPlayEnrollmentModel) throws -> SINFApplicationMetadata {
        guard data.count <= maxSINFBytes else { throw Failure.oversizedSINF }
        let bytes = [UInt8](data)
        let (outer, schi) = try parseSINFStructure(bytes)

        // Validate fixed-size required scheme fields & reject unknown fields.
        let requiredSizes: [(String, Int)] = [("user", 4), ("key ", 4), ("iviv", 16), ("name", 256)]
        for (tag, expected) in requiredSizes {
            guard let atom = schi[tag], atom.length == expected else {
                throw Failure.unsupportedLayout("scheme field \(tag)")
            }
        }
        for (tag, atom) in schi {
            switch tag {
            case "user", "key ", "iviv", "righ", "name", "priv":
                break
            case "crdt", "asdt":
                guard atom.length == 4 else { throw Failure.unsupportedLayout("optional field \(tag)") }
            default:
                throw Failure.unsupportedLayout("unknown scheme field \(tag)")
            }
        }

        let sinfSelector = SINFSelector(
            userID: readBE32(bytes, at: schi["user"]!.start),
            keyIndex: readBE32(bytes, at: schi["key "]!.start)
        )
        let modelSelector = SINFSelector(userID: model.userID, keyIndex: model.keyIndex)
        guard sinfSelector == modelSelector else {
            throw Failure.modelSelectorMismatch(expected: sinfSelector, actual: modelSelector)
        }

        try validatePrivateRecordHeader(bytes: bytes, model: model, schi: schi)

        guard let righAtom = schi["righ"] else {
            throw Failure.unsupportedLayout("missing rights")
        }
        let visibleRights = Array(bytes[righAtom.start..<righAtom.end])
        let (parsedRights, rightsTail) = try parseRights(visibleRights)

        guard let privAtom = schi["priv"] else {
            throw Failure.unsupportedLayout("missing priv")
        }
        let privBytes = Array(bytes[privAtom.start..<privAtom.end])
        guard privBytes.count >= 32 else {
            throw Failure.unsupportedLayout("truncated priv")
        }
        let blockBytes = ((privBytes.count - 16) / 16) * 16
        let trailerCount = privBytes.count - 16 - blockBytes
        guard trailerCount == 0 || trailerCount == 8 else {
            throw Failure.unsupportedLayout("priv trailer length \(trailerCount)")
        }
        for idx in (16 + blockBytes)..<privBytes.count {
            guard privBytes[idx] == 0 else {
                throw Failure.privateFieldMismatch("nonzero priv padding")
            }
        }

        var decoded = [UInt8](repeating: 0, count: 16 + blockBytes)
        defer { wipeBytes(&decoded) }
        for i in 0..<(16 + blockBytes) {
            decoded[i] = model.decodeByte(privBytes[i], at: i)
        }
        var bodyCipher = Array(decoded[16..<(16 + blockBytes)])
        var bodyIV = Array(decoded[0..<16])
        defer { wipeBytes(&bodyCipher); wipeBytes(&bodyIV) }
        var plain: [UInt8] = []
        defer { wipeBytes(&plain) }
        do {
            plain = try FairPlayCrypto.aes128CBC(input: bodyCipher, key: model.aesKey, iv: bodyIV, encrypt: false)
        } catch {
            throw Failure.privateFieldMismatch("AES decrypt failed")
        }
        if trailerCount > 0 {
            plain.append(contentsOf: privBytes[(16 + blockBytes)...])
        }

        let innerAtoms = try parseAtoms(plain, start: 0, end: plain.count)
        let expectedInner = ["key ", "iviv", "tmpr", "righ", "name"]
        guard innerAtoms.count == 5, zip(innerAtoms, expectedInner).allSatisfy({ $0.0.name == $0.1 }) else {
            throw Failure.privateFieldMismatch("inner atom ordering")
        }
        guard innerAtoms[0].length == 16, innerAtoms[1].length == 16, innerAtoms[2].length == 16 else {
            throw Failure.privateFieldMismatch("inner key/iv/tmpr length")
        }
        guard innerAtoms[4].length == 256 else {
            throw Failure.privateFieldMismatch("inner name length")
        }
        let privateRights = Array(plain[innerAtoms[3].start..<innerAtoms[3].end])
        guard privateRights == visibleRights else {
            throw Failure.privateFieldMismatch("visible and private rights differ")
        }

        let appKey = Array(plain[innerAtoms[0].start..<innerAtoms[0].end])
        let privateIV = Array(plain[innerAtoms[1].start..<innerAtoms[1].end])
        let formatBytes = Array(bytes[outer[0].start..<outer[0].end])
        let schemeBytes = Array(bytes[outer[1].start..<outer[1].end])

        guard formatBytes == SINFApplicationMetadata.expectedFormat,
              schemeBytes == SINFApplicationMetadata.expectedScheme,
              parsedRights.medi == 128 else {
            throw Failure.unsupportedLayout("content profile requires game/itun medi=128")
        }

        let logical = logicalKey(fromInnerKey: appKey)
        let logicalHash = FairPlayCrypto.sha256Hex(logical)

        return SINFApplicationMetadata(
            rights: parsedRights,
            rightsTail: rightsTail,
            contentKey: appKey,
            privateIV: privateIV,
            format: formatBytes,
            scheme: schemeBytes,
            logicalKeySHA256: logicalHash
        )
    }

    // MARK: - Synthesize & re-wrap destination SINF

    static func synthesizeSINF(metadata: SINFApplicationMetadata, destination: FairPlayEnrollmentModel) throws -> Data {
        guard metadata.contentKey.count == 16,
              metadata.privateIV.count == 16,
              metadata.format == SINFApplicationMetadata.expectedFormat,
              metadata.scheme == SINFApplicationMetadata.expectedScheme,
              metadata.rights.medi == 128,
              metadata.rightsTail.count == 8 || metadata.rightsTail.count == 16 else {
            throw Failure.unsupportedLayout("invalid application metadata")
        }

        let rights = metadata.serializedRights()
        var plain = [UInt8]()
        defer { wipeBytes(&plain) }
        plain.append(contentsOf: makeAtom("key ", payload: metadata.contentKey))
        plain.append(contentsOf: makeAtom("iviv", payload: metadata.privateIV))
        plain.append(contentsOf: makeAtom("tmpr", payload: [UInt8](repeating: 0, count: 16)))
        plain.append(contentsOf: makeAtom("righ", payload: rights))
        plain.append(contentsOf: makeAtom("name", payload: [UInt8](repeating: 0, count: 256)))

        let n = (plain.count / 16) * 16
        let trailer = plain.count - n
        guard trailer == 0 || trailer == 8 else {
            throw Failure.unsupportedLayout("private trailer \(trailer)")
        }
        for idx in n..<plain.count {
            guard plain[idx] == 0 else {
                throw Failure.privateFieldMismatch("nonzero private trailer")
            }
        }

        let visibleIV = FairPlayCrypto.randomBytes(count: 16)
        let visibleName = [UInt8](repeating: 0, count: 256)
        // Since visibleName starts with 0x00, MD5(name_cstr || visibleIV) == MD5(visibleIV).
        let headerIV = FairPlayCrypto.md5(visibleIV)

        var complete = [UInt8]()
        defer { wipeBytes(&complete) }
        complete.reserveCapacity(16 + n)
        complete.append(contentsOf: privateRecordHeader)
        complete.append(contentsOf: plain[0..<n])

        let encryptedRaw: [UInt8]
        do {
            encryptedRaw = try FairPlayCrypto.aes128CBC(input: complete, key: destination.aesKey, iv: headerIV, encrypt: true)
        } catch {
            throw Failure.verificationFailed("AES encrypt failed")
        }

        var privPayload = [UInt8](repeating: 0, count: 16 + plain.count)
        for i in 0..<encryptedRaw.count {
            privPayload[i] = destination.encodeByte(encryptedRaw[i], at: i)
        }
        if trailer > 0 {
            for j in 0..<trailer {
                privPayload[16 + n + j] = plain[n + j]
            }
        }

        var schi = [UInt8]()
        schi.append(contentsOf: makeAtom("user", payload: be32Bytes(destination.userID)))
        schi.append(contentsOf: makeAtom("key ", payload: be32Bytes(destination.keyIndex)))
        schi.append(contentsOf: makeAtom("iviv", payload: visibleIV))
        schi.append(contentsOf: makeAtom("righ", payload: rights))
        schi.append(contentsOf: makeAtom("name", payload: visibleName))
        schi.append(contentsOf: makeAtom("priv", payload: privPayload))

        var outer = [UInt8]()
        outer.append(contentsOf: makeAtom("frma", payload: metadata.format))
        outer.append(contentsOf: makeAtom("schm", payload: metadata.scheme))
        outer.append(contentsOf: makeAtom("schi", payload: schi))
        outer.append(contentsOf: makeAtom("sign", payload: [UInt8](repeating: 0, count: 128)))

        let sinfData = Data(makeAtom("sinf", payload: outer))

        // Self-verify round-trip with destination model before returning.
        var roundTrip = try extractMetadata(sinf: sinfData, model: destination)
        defer { roundTrip.clearSecrets() }
        guard roundTrip.contentKey == metadata.contentKey,
              roundTrip.privateIV == metadata.privateIV,
              roundTrip.logicalKeySHA256 == metadata.logicalKeySHA256,
              roundTrip.rights == metadata.rights,
              roundTrip.rightsTail == metadata.rightsTail else {
            throw Failure.verificationFailed("rewrapped SINF content key or rights mismatch")
        }
        return sinfData
    }

    static func rewrapSINF(
        sourceSINF: Data,
        sourceModel: FairPlayEnrollmentModel,
        destinationModel: FairPlayEnrollmentModel
    ) throws -> Data {
        if sourceModel.userID == destinationModel.userID && sourceModel.keyIndex == destinationModel.keyIndex {
            throw Failure.sameAccountModel
        }
        var metadata = try extractMetadata(sinf: sourceSINF, model: sourceModel)
        defer { metadata.clearSecrets() }
        return try synthesizeSINF(metadata: metadata, destination: destinationModel)
    }

    // MARK: - Rights & integer helpers

    private static func wipeBytes(_ buffer: inout [UInt8]) {
        guard !buffer.isEmpty else { return }
        #if canImport(Darwin)
        let count = buffer.count
        buffer.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
        #else
        for i in buffer.indices { buffer[i] = 0 }
        #endif
    }

    private static func parseRights(_ rights: [UInt8]) throws -> (SINFRights, [UInt8]) {
        guard rights.count == 80 || rights.count == 88 else {
            throw Failure.unsupportedLayout("rights length \(rights.count)")
        }
        let expectedTags = ["veID", "plat", "aver", "tran", "sing", "song", "tool", "medi", "mode"]
        for (i, expected) in expectedTags.enumerated() {
            let tag = String(bytes: rights[(i * 8)..<(i * 8 + 4)], encoding: .isoLatin1) ?? ""
            guard tag == expected else {
                throw Failure.unsupportedLayout("rights tag \(tag)")
            }
        }
        let parsed = SINFRights(
            veID: readBE32(rights, at: 4),
            plat: readBE32(rights, at: 12),
            aver: readBE32(rights, at: 20),
            sing: readBE32(rights, at: 36),
            song: readBE32(rights, at: 44),
            tool: readBE32(rights, at: 52),
            medi: readBE32(rights, at: 60),
            mode: readBE32(rights, at: 68)
        )
        guard parsed.medi == 128 else {
            throw Failure.unsupportedLayout("unsupported media class \(parsed.medi)")
        }
        return (parsed, Array(rights[72...]))
    }

    static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    static func be32Bytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value >> 24),
            UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8),
            UInt8(truncatingIfNeeded: value)
        ]
    }
}

#if canImport(ZIPFoundation)
/// IPA-level inspection and lossless SINF transfer service.
enum SINFTransferService {
    struct IPAInspection: Equatable, Sendable {
        let appName: String
        let bundleID: String
        let version: String
        let primarySINFPath: String
        let sinfPathsInArchive: [String]
        let selector: SINFSelector
        let sourceSize: Int64
    }

    struct TransferOutcome: Sendable {
        let outputURL: URL
        let appName: String
        let bundleID: String
        let version: String
        let sourceSelector: SINFSelector
        let destinationSelector: SINFSelector
        let replacedSINFCount: Int
        let outputBytes: Int64
        let elapsed: TimeInterval
    }

    enum ServiceError: LocalizedError {
        case unreadableArchive
        case unsafeArchive(String)
        case missingMainBundle
        case missingSINF
        case multipleDistinctSINFs(Int)
        case outputWriteFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadableArchive:
                return "无法打开该 IPA 安装包。"
            case .unsafeArchive(let detail):
                return "安装包包含不安全的条目（\(detail)）。"
            case .missingMainBundle:
                return "安装包中未找到有效的 Payload/*.app/Info.plist。"
            case .missingSINF:
                return "安装包中未找到加密 SINF 授权文件（可能已解密或不完整）。"
            case .multipleDistinctSINFs(let count):
                return "检测到 \(count) 份不同的 SINF 授权，目前仅支持单主授权 IPA 转移。"
            case .outputWriteFailed(let detail):
                return "写入转移后的 IPA 失败：\(detail)"
            }
        }
    }

    private static let maxArchiveEntries = 100_000
    private static let maxInMemoryEntryBytes = 4 * 1024 * 1024
    private static let maxSingleEntryBytes: UInt64 = 4 * 1024 * 1024 * 1024
    private static let maxCumulativeBytes: UInt64 = 8 * 1024 * 1024 * 1024

    static func inspectIPA(_ ipaURL: URL) throws -> IPAInspection {
        guard let archive = try? Archive(url: ipaURL, accessMode: .read, pathEncoding: nil) else {
            throw ServiceError.unreadableArchive
        }
        var infoEntry: Entry?
        var sinfEntries: [Entry] = []
        var seenPaths = Set<String>()
        var entryCount = 0
        for entry in archive {
            entryCount += 1
            guard entryCount <= maxArchiveEntries else {
                throw ServiceError.unsafeArchive("too many archive entries")
            }
            guard isSafeEntryPath(entry.path) else {
                throw ServiceError.unsafeArchive(entry.path)
            }
            guard seenPaths.insert(entry.path).inserted else {
                throw ServiceError.unsafeArchive("duplicate entry \(entry.path)")
            }
            if entry.type == .symlink {
                throw ServiceError.unsafeArchive("symlink")
            }
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 3, parts[0] == "Payload", parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                guard infoEntry == nil else {
                    throw ServiceError.unsafeArchive("multiple app bundles")
                }
                infoEntry = entry
            } else if entry.type == .file, entry.path.hasSuffix(".sinf"), !isAppleDouble(entry.path) {
                sinfEntries.append(entry)
            }
        }
        guard let infoEntry else { throw ServiceError.missingMainBundle }
        let infoData = try extractSmall(infoEntry, from: archive, limit: 4 * 1024 * 1024)
        guard let infoPlist = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              let executable = infoPlist["CFBundleExecutable"] as? String,
              !executable.isEmpty, !executable.contains("/"), !executable.contains("\\") else {
            throw ServiceError.missingMainBundle
        }
        let appDir = String(infoEntry.path.dropLast("Info.plist".count))
        let primaryPath = "\(appDir)SC_Info/\(executable).sinf"
        guard let primaryIndex = sinfEntries.firstIndex(where: { $0.path == primaryPath }) else {
            throw ServiceError.missingSINF
        }
        let primaryData = try extractSmall(sinfEntries[primaryIndex], from: archive, limit: SINFTransferCore.maxSINFBytes)
        let selector = try SINFTransferCore.parseSelector(sinf: primaryData)

        // Ensure any replicated SINFs present in the IPA carry identical bytes (single-license invariant).
        var distinct = Set<Data>([primaryData])
        for (idx, entry) in sinfEntries.enumerated() where idx != primaryIndex {
            let other = try extractSmall(entry, from: archive, limit: SINFTransferCore.maxSINFBytes)
            distinct.insert(other)
        }
        guard distinct.count == 1 else {
            throw ServiceError.multipleDistinctSINFs(distinct.count)
        }

        let appName = (infoPlist["CFBundleDisplayName"] as? String)
            ?? (infoPlist["CFBundleName"] as? String)
            ?? ipaURL.deletingPathExtension().lastPathComponent
        let bundleID = (infoPlist["CFBundleIdentifier"] as? String) ?? ""
        let version = (infoPlist["CFBundleShortVersionString"] as? String) ?? ""
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? Int64) ?? 0

        return IPAInspection(
            appName: appName,
            bundleID: bundleID,
            version: version,
            primarySINFPath: primaryPath,
            sinfPathsInArchive: sinfEntries.map(\.path).sorted(),
            selector: selector,
            sourceSize: fileSize
        )
    }

    /// Losslessly transfers SINF authorization from `sourceModel` to `destinationModel`
    /// without modifying any encrypted Mach-O binary or Apple code signature.
    /// Omits source `iTunesMetadata.plist`, `META-INF/`, and `_MASReceipt/` so no source
    /// Apple Account identifiers leak into the destination IPA.
    static func transferIPA(
        sourceURL: URL,
        sourceModel: FairPlayEnrollmentModel,
        destinationModel: FairPlayEnrollmentModel,
        destinationLabel: String,
        outputDirectory: URL? = nil,
        progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) throws -> TransferOutcome {
        let started = Date()
        progress(0.05, AppText.text("正在检查源安装包与 SINF 授权…"))
        let inspection = try inspectIPA(sourceURL)

        guard let sourceArchive = try? Archive(url: sourceURL, accessMode: .read, pathEncoding: nil),
              let primaryEntry = sourceArchive[inspection.primarySINFPath] else {
            throw ServiceError.unreadableArchive
        }
        let sourceSINF = try extractSmall(primaryEntry, from: sourceArchive, limit: SINFTransferCore.maxSINFBytes)

        progress(0.15, AppText.text("正在提取内容密钥并重签目标 SINF…"))
        let newSINF = try SINFTransferCore.rewrapSINF(
            sourceSINF: sourceSINF,
            sourceModel: sourceModel,
            destinationModel: destinationModel
        )

        let fm = FileManager.default
        let destDir = outputDirectory ?? FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Packages", isDirectory: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let safeTag = sanitizeFilenameComponent(destinationLabel.isEmpty ? destinationModel.userIDHex : destinationLabel)
        let baseStem = sanitizeFilenameComponent(sourceURL.deletingPathExtension().lastPathComponent, maxLength: 60)
        let outputURL = uniqueOutputURL(in: destDir, stem: "\(baseStem)-sinf-\(safeTag)")
        let tempURL = destDir.appendingPathComponent(".\(UUID().uuidString).sinf.tmp.ipa")
        try? fm.removeItem(at: tempURL)
        defer { try? fm.removeItem(at: tempURL) }

        guard let outArchive = try? Archive(url: tempURL, accessMode: .create, pathEncoding: nil) else {
            throw ServiceError.outputWriteFailed("无法创建临时安装包")
        }

        let sinfPathSet = Set(inspection.sinfPathsInArchive)
        var entries: [Entry] = []
        var seenPaths = Set<String>()
        for entry in sourceArchive {
            guard entries.count < maxArchiveEntries else {
                throw ServiceError.unsafeArchive("too many archive entries")
            }
            guard isSafeEntryPath(entry.path) else {
                throw ServiceError.unsafeArchive(entry.path)
            }
            guard seenPaths.insert(entry.path).inserted else {
                throw ServiceError.unsafeArchive("duplicate entry \(entry.path)")
            }
            if entry.type == .symlink {
                throw ServiceError.unsafeArchive("symlink")
            }
            entries.append(entry)
        }
        let total = max(entries.count, 1)
        var replacedCount = 0
        var cumulativeBytes: UInt64 = 0

        for (index, entry) in entries.enumerated() {
            if index % 40 == 0 {
                let frac = 0.2 + 0.72 * Double(index) / Double(total)
                progress(frac, AppText.text("正在重建安装包（\(index)/\(total)）…"))
            }
            let path = entry.path
            if shouldStripOnTransfer(path) {
                continue
            }
            if entry.type == .directory {
                continue
            }

            if sinfPathSet.contains(path) {
                cumulativeBytes &+= UInt64(newSINF.count)
                guard cumulativeBytes <= maxCumulativeBytes else {
                    throw ServiceError.unsafeArchive("oversized archive")
                }
                try addData(newSINF, to: outArchive, path: path)
                replacedCount += 1
            } else {
                cumulativeBytes = try copyEntry(entry, from: sourceArchive, to: outArchive, cumulativeBytes: cumulativeBytes)
            }
        }

        guard replacedCount >= 1 else {
            throw ServiceError.missingSINF
        }

        progress(0.95, AppText.text("正在校验目标 SINF 与安装包完整性…"))
        guard let verifyArchive = try? Archive(url: tempURL, accessMode: .read, pathEncoding: nil),
              let verifyEntry = verifyArchive[inspection.primarySINFPath] else {
            throw ServiceError.outputWriteFailed("写入产物无法重新打开校验")
        }
        let verifySINF = try extractSmall(verifyEntry, from: verifyArchive, limit: SINFTransferCore.maxSINFBytes)
        var verifiedMeta = try SINFTransferCore.extractMetadata(sinf: verifySINF, model: destinationModel)
        verifiedMeta.clearSecrets()

        do {
            try fm.moveItem(at: tempURL, to: outputURL)
        } catch {
            throw ServiceError.outputWriteFailed(error.localizedDescription)
        }
        let outBytes = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        progress(1.0, AppText.text("SINF 授权转移完成"))

        return TransferOutcome(
            outputURL: outputURL,
            appName: inspection.appName,
            bundleID: inspection.bundleID,
            version: inspection.version,
            sourceSelector: inspection.selector,
            destinationSelector: SINFSelector(userID: destinationModel.userID, keyIndex: destinationModel.keyIndex),
            replacedSINFCount: replacedCount,
            outputBytes: outBytes,
            elapsed: Date().timeIntervalSince(started)
        )
    }

    // MARK: - Archive helpers

    private static func isSafeEntryPath(_ raw: String) -> Bool {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\\"), !raw.contains("\0") else {
            return false
        }
        var norm = raw
        while norm.contains("//") { norm = norm.replacingOccurrences(of: "//", with: "/") }
        if norm.hasSuffix("/") { norm.removeLast() }
        guard !norm.isEmpty else { return false }
        return norm.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func isAppleDouble(_ path: String) -> Bool {
        let base = (path as NSString).lastPathComponent
        return path.hasPrefix("__MACOSX/") && base.hasPrefix("._")
    }

    private static func shouldStripOnTransfer(_ path: String) -> Bool {
        if isAppleDouble(path) { return true }
        let parts = path.split(separator: "/").map(String.init)
        guard let first = parts.first else { return false }
        if first.caseInsensitiveCompare("META-INF") == .orderedSame { return true }
        if parts.count == 1 && first.caseInsensitiveCompare("iTunesMetadata.plist") == .orderedSame { return true }
        if parts.contains(where: { $0.caseInsensitiveCompare("_MASReceipt") == .orderedSame }) { return true }
        return false
    }

    private static func extractSmall(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        guard entry.type == .file, entry.uncompressedSize <= UInt64(limit) else {
            throw ServiceError.unsafeArchive("oversized \(entry.path)")
        }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry, bufferSize: 16 * 1024) { chunk in
            guard data.count + chunk.count <= limit else {
                throw ServiceError.unsafeArchive("oversized \(entry.path)")
            }
            data.append(chunk)
        }
        return data
    }

    private static func addData(
        _ data: Data,
        to archive: Archive,
        path: String,
        modificationDate: Date = Date(),
        permissions: UInt16? = nil
    ) throws {
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            modificationDate: modificationDate,
            permissions: permissions,
            compressionMethod: .deflate,
            provider: { position, size in
                let start = Int(position)
                let end = min(start + size, data.count)
                return data.subdata(in: start..<end)
            }
        )
    }

    private static func copyEntry(
        _ entry: Entry,
        from source: Archive,
        to destination: Archive,
        cumulativeBytes: UInt64
    ) throws -> UInt64 {
        guard entry.type == .file else {
            throw ServiceError.unsafeArchive(entry.path)
        }
        guard entry.uncompressedSize <= maxSingleEntryBytes else {
            throw ServiceError.unsafeArchive("oversized \(entry.path)")
        }
        var totalSoFar = cumulativeBytes
        // Stream via a temporary file for large binaries (> 4 MB) so memory stays bounded on iOS,
        // while always enforcing actual decompressed byte counts against spoofed ZIP headers.
        if entry.uncompressedSize <= UInt64(maxInMemoryEntryBytes) {
            var data = Data()
            data.reserveCapacity(Int(entry.uncompressedSize))
            _ = try source.extract(entry, bufferSize: 64 * 1024) { chunk in
                guard data.count + chunk.count <= maxInMemoryEntryBytes else {
                    throw ServiceError.unsafeArchive("oversized \(entry.path)")
                }
                let next = totalSoFar.addingReportingOverflow(UInt64(chunk.count))
                guard !next.overflow, next.partialValue <= maxCumulativeBytes else {
                    throw ServiceError.unsafeArchive("oversized archive")
                }
                totalSoFar = next.partialValue
                data.append(chunk)
            }
            let attrs = entry.fileAttributes
            let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value
            let modDate = (attrs[.modificationDate] as? Date) ?? Date()
            try addData(data, to: destination, path: entry.path, modificationDate: modDate, permissions: perms)
        } else {
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("sinf-copy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            guard FileManager.default.createFile(atPath: scratch.path, contents: nil) else {
                throw ServiceError.outputWriteFailed("无法创建临时文件")
            }
            let handle = try FileHandle(forWritingTo: scratch)
            var entryBytes: UInt64 = 0
            do {
                _ = try source.extract(entry, bufferSize: 256 * 1024) { chunk in
                    let nextEntry = entryBytes.addingReportingOverflow(UInt64(chunk.count))
                    let nextTotal = totalSoFar.addingReportingOverflow(UInt64(chunk.count))
                    guard !nextEntry.overflow, nextEntry.partialValue <= maxSingleEntryBytes,
                          !nextTotal.overflow, nextTotal.partialValue <= maxCumulativeBytes else {
                        throw ServiceError.unsafeArchive("oversized \(entry.path)")
                    }
                    entryBytes = nextEntry.partialValue
                    totalSoFar = nextTotal.partialValue
                    try handle.write(contentsOf: chunk)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            let attrs = entry.fileAttributes
            if let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue {
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: scratch.path)
            }
            try destination.addEntry(with: entry.path, fileURL: scratch, compressionMethod: .deflate)
        }
        return totalSoFar
    }

    private static func sanitizeFilenameComponent(_ raw: String, maxLength: Int = 24) -> String {
        let disallowed = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let cleaned = raw.components(separatedBy: disallowed).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(cleaned.prefix(maxLength))
        return clipped.isEmpty ? "transferred" : clipped
    }

    private static func uniqueOutputURL(in directory: URL, stem: String) -> URL {
        let fm = FileManager.default
        let first = directory.appendingPathComponent("\(stem).ipa")
        if !fm.fileExists(atPath: first.path) { return first }
        for idx in 2...999 {
            let candidate = directory.appendingPathComponent("\(stem)-\(idx).ipa")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6)).ipa")
    }
}
#endif
