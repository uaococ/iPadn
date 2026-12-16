import Foundation
import ZIPFoundation

/// One decrypted binary, as measured after packing.
struct FairPlayFileReport: Sendable {
    let path: String
    let cryptsize: Int
    let entropy: Double
    let codeWords: Int
    let cryptid: UInt32
    /// True when the slice was encrypted before this run.
    let wasEncrypted: Bool

    /// `codeWords` stays in the report as a diagnostic, and also confirms
    /// high-entropy constant-table binaries (such as CJK codec tables like
    /// `_codecs_cn`, whose plaintext entropy lands around 7.50–7.70 while
    /// ARM64 code landmarks surge 0→23). Heavily obfuscated or data-only
    /// payloads with zero landmarks continue to pass whenever entropy < 7.5.
    var ok: Bool {
        guard cryptid == 0 else { return false }
        guard wasEncrypted else { return true }
        if entropy < 7.5 { return true }
        return entropy < 7.8 && codeWords >= 8
    }
}

struct FairPlayVerification: Sendable {
    let files: [FairPlayFileReport]
    let machOCount: Int
    let encryptedRemaining: Int
    let failures: [String]
    let totalBytes: Int64

    var isClean: Bool { encryptedRemaining == 0 && failures.isEmpty }

    var summary: String {
        let decrypted = files.filter { $0.wasEncrypted && $0.ok }.count
        var text = AppText.text("Mach-O \(machOCount) 个，本次解密 \(decrypted) 个，残留加密 \(encryptedRemaining) 个")
        if !failures.isEmpty { text += AppText.text("，校验失败 \(failures.count) 个") }
        return text
    }
}

/// Post-pack verification: proves the exported IPA contains real decrypted code,
/// not just a cleared `cryptid`.
enum FairPlayVerifier {

    static func entropy(_ bytes: Data) -> Double {
        guard !bytes.isEmpty else { return 0 }
        var histogram = [Int](repeating: 0, count: 256)
        bytes.withUnsafeBytes { raw in
            for byte in raw { histogram[Int(byte)] += 1 }
        }
        let total = Double(bytes.count)
        var value = 0.0
        for count in histogram where count > 0 {
            let q = Double(count) / total
            value -= q * log2(q)
        }
        return value
    }

    static func codeWords(_ bytes: Data) -> Int {
        var count = 0
        bytes.withUnsafeBytes { raw in
            var index = 0
            while index + 4 <= raw.count {
                let word = raw.loadUnaligned(fromByteOffset: index, as: UInt32.self)
                if word == 0xd65f03c0 || word == 0xd503237f || word == 0xd65f0fff { count += 1 }
                index += 4
            }
        }
        return count
    }

    struct SliceCryptInfo: Sendable {
        let sliceOffset: Int
        let cryptoff: Int
        let cryptsize: Int
        let cryptid: UInt32
    }

    private static func thinSlice(_ data: Data, at sliceOffset: Int) -> SliceCryptInfo? {
        guard sliceOffset >= 0, data.count >= 32, sliceOffset <= data.count - 32 else { return nil }
        let header = data.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32) in
            (raw.loadUnaligned(fromByteOffset: sliceOffset, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: sliceOffset + 16, as: UInt32.self),
             raw.loadUnaligned(fromByteOffset: sliceOffset + 20, as: UInt32.self))
        }
        guard header.0 == 0xfeedfacf else { return nil }
        let ncmds = header.1
        let sizeofcmds = header.2
        let remainingAfterHeader = data.count - 32 - sliceOffset
        guard sizeofcmds > 0, sizeofcmds <= 16 * 1024 * 1024, Int(sizeofcmds) <= remainingAfterHeader else { return nil }
        var position = sliceOffset + 32
        let end = position + Int(sizeofcmds)
        var best: SliceCryptInfo?
        for _ in 0..<ncmds {
            guard position <= end - 8 else { break }
            let pair = data.withUnsafeBytes { raw -> (UInt32, UInt32) in
                (raw.loadUnaligned(fromByteOffset: position, as: UInt32.self),
                 raw.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self))
            }
            guard pair.1 >= 8, (pair.1 & 3) == 0, Int(pair.1) <= end - position else { break }
            if pair.0 == 0x21 || pair.0 == 0x2c {
                let minSize = pair.0 == 0x2c ? 24 : 20
                guard Int(pair.1) >= minSize, position <= end - minSize else { break }
                let values = data.withUnsafeBytes { raw -> (UInt32, UInt32, UInt32) in
                    (raw.loadUnaligned(fromByteOffset: position + 8, as: UInt32.self),
                     raw.loadUnaligned(fromByteOffset: position + 12, as: UInt32.self),
                     raw.loadUnaligned(fromByteOffset: position + 16, as: UInt32.self))
                }
                let candidate = SliceCryptInfo(sliceOffset: sliceOffset,
                                               cryptoff: Int(values.0),
                                               cryptsize: Int(values.1),
                                               cryptid: values.2)
                if best == nil || best?.cryptid == 0 || candidate.cryptid != 0 {
                    best = candidate
                }
            }
            position += Int(pair.1)
        }
        return best
    }

    static func fat64ArchOffsets(_ data: Data) -> [Int]? {
        guard data.count >= 8 else { return nil }
        let magicBE = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) }
        guard magicBE == 0xcafebabe || magicBE == 0xcafebabf else { return nil }
        let is64 = magicBE == 0xcafebabf
        let count = Int(min(data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }, 64))
        let stride = is64 ? 32 : 20
        guard 8 + count * stride <= data.count else { return nil }
        var offsets: [Int] = []
        for i in 0..<count {
            let base = 8 + i * stride
            let cputype = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: base, as: UInt32.self)) }
            guard (cputype & 0x0100_0000) != 0 else { continue }
            let off: UInt64 = data.withUnsafeBytes {
                if is64 {
                    return UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: base + 8, as: UInt64.self))
                }
                return UInt64(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: base + 8, as: UInt32.self)))
            }
            if off <= UInt64(Int.max) { offsets.append(Int(off)) }
        }
        return offsets
    }

    /// Reads 64-bit encrypted slices from thin (`0xfeedfacf`) or FAT (`0xcafebabe`/`0xcafebabf`) Mach-O headers.
    static func slices(_ data: Data) -> [SliceCryptInfo] {
        if let offsets = fat64ArchOffsets(data) {
            return offsets.compactMap { thinSlice(data, at: $0) }
        }
        if let single = thinSlice(data, at: 0) {
            return [single]
        }
        return []
    }

    /// Relative path matcher for `FairPlayDecryptor`'s `wasEncrypted` keys (relative to `Payload/<App>.app/`).
    static func matchesRelativePath(_ payloadRelativePath: String, expectedKey key: String) -> Bool {
        if payloadRelativePath == key { return true }
        if let slash = payloadRelativePath.firstIndex(of: "/"),
           payloadRelativePath[..<slash].hasSuffix(".app") {
            let bundleRelative = String(payloadRelativePath[payloadRelativePath.index(after: slash)...])
            if bundleRelative == key { return true }
        }
        return payloadRelativePath.hasSuffix("/" + key)
    }

    private struct EnoughData: Error {}

    /// O(1)-memory streaming accumulator for Shannon entropy and ARM64 code landmark counts
    /// across chunked `ZIPFoundation` extraction, eliminating 256–512 MiB transient RAM spikes.
    private struct StreamingSliceMetrics {
        let start: Int
        let end: Int
        let cryptid: UInt32
        let requestedCryptSize: Int
        var histogram = [Int](repeating: 0, count: 256)
        var bytesSeen: Int = 0
        var codeWords: Int = 0
        private var carry: (UInt8, UInt8, UInt8) = (0, 0, 0)
        private var carryCount: Int = 0

        init(info: SliceCryptInfo, cap: Int) {
            self.cryptid = info.cryptid
            self.requestedCryptSize = max(0, info.cryptsize)
            let (rawStart, startOverflow) = info.sliceOffset.addingReportingOverflow(info.cryptoff)
            if startOverflow || rawStart < 0 || rawStart >= cap {
                self.start = cap
                self.end = cap
            } else {
                self.start = rawStart
                let (rawEnd, endOverflow) = rawStart.addingReportingOverflow(self.requestedCryptSize)
                let clampedEnd = endOverflow ? cap : min(rawEnd, cap)
                self.end = max(self.start, clampedEnd)
            }
        }

        mutating func consume(chunk: Data, chunkStart: Int) {
            let chunkEnd = chunkStart + chunk.count
            let lo = max(start, chunkStart)
            let hi = min(end, chunkEnd)
            guard hi > lo else { return }

            let relStart = lo - chunkStart
            let relCount = hi - lo
            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let ptr = base.advanced(by: relStart)
                // Histogram pass
                for i in 0..<relCount {
                    histogram[Int(ptr[i])] += 1
                }
                bytesSeen += relCount

                // 4-byte aligned ARM64 instruction word pass (matching `codeWords(_:)` bit-for-bit)
                var pos = 0
                if carryCount > 0 {
                    var wordBytes: [UInt8] = [carry.0, carry.1, carry.2, 0]
                    while carryCount < 4 && pos < relCount {
                        wordBytes[carryCount] = ptr[pos]
                        carryCount += 1
                        pos += 1
                    }
                    if carryCount == 4 {
                        let word = UInt32(wordBytes[0])
                            | (UInt32(wordBytes[1]) << 8)
                            | (UInt32(wordBytes[2]) << 16)
                            | (UInt32(wordBytes[3]) << 24)
                        if word == 0xd65f03c0 || word == 0xd503237f || word == 0xd65f0fff {
                            codeWords += 1
                        }
                        carryCount = 0
                    }
                }
                while pos + 4 <= relCount {
                    let word = UInt32(ptr[pos])
                        | (UInt32(ptr[pos + 1]) << 8)
                        | (UInt32(ptr[pos + 2]) << 16)
                        | (UInt32(ptr[pos + 3]) << 24)
                    if word == 0xd65f03c0 || word == 0xd503237f || word == 0xd65f0fff {
                        codeWords += 1
                    }
                    pos += 4
                }
                if pos < relCount {
                    let rem = relCount - pos
                    carryCount = rem
                    carry.0 = ptr[pos]
                    carry.1 = rem > 1 ? ptr[pos + 1] : 0
                    carry.2 = rem > 2 ? ptr[pos + 2] : 0
                }
            }
        }

        var entropyValue: Double {
            guard bytesSeen > 0 else { return 0 }
            let total = Double(bytesSeen)
            var value = 0.0
            for count in histogram where count > 0 {
                let q = Double(count) / total
                value -= q * log2(q)
            }
            return value
        }
    }

    /// Reads an entry, stopping once `limit` bytes are in memory. Used only for
    /// small Mach-O / FAT header prefixes.
    private static func read(_ archive: Archive, _ entry: Entry, limit: Int) -> Data {
        var data = Data()
        let cappedLimit = max(limit, 64 << 10)
        let reserve = Int(min(entry.uncompressedSize, UInt64(cappedLimit)))
        data.reserveCapacity(reserve)
        do {
            _ = try archive.extract(entry, bufferSize: 1 << 16, skipCRC32: true) { chunk in
                data.append(chunk)
                if data.count >= limit { throw EnoughData() }
            }
        } catch {
            // EnoughData or a truncated entry: what was read is what we check.
        }
        return data
    }

    /// Verifies the packaged IPA entry by entry using O(1)-memory streaming for
    /// encrypted Mach-O code ranges: every 64-bit Mach-O slice must have `cryptid == 0`,
    /// and every slice that was encrypted before must now look like real code.
    static func verify(ipa url: URL, wasEncrypted: [String: Int]) throws -> FairPlayVerification {
        guard let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil) else {
            throw ToolError.message(AppText.text("无法打开导出的安装包"))
        }
        var files: [FairPlayFileReport] = []
        var remaining = 0
        var failures: [String] = []
        var total: Int64 = 0
        let maxVerifySliceCap = 256 << 20

        for entry in archive where entry.type == .file {
            guard entry.uncompressedSize >= 32 else { continue }
            // Header first: it tells how much of the file verification needs.
            var head = read(archive, entry, limit: 64 << 10)
            if let offsets = fat64ArchOffsets(head),
               let maxOffset = offsets.max(),
               maxOffset >= 0,
               maxOffset < maxVerifySliceCap,
               maxOffset + (64 << 10) > head.count {
                head = read(archive, entry, limit: min(maxOffset + (64 << 10), maxVerifySliceCap))
            } else if head.count >= 32 {
                let thinMeta = head.withUnsafeBytes { raw -> (UInt32, UInt32) in
                    (raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self),
                     raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
                }
                if thinMeta.0 == 0xfeedfacf {
                    let sizeofcmds = thinMeta.1
                    let maxHeaderLimit: UInt32 = 16 << 20
                    if sizeofcmds > 0, sizeofcmds <= maxHeaderLimit {
                        let headerNeeded = 32 + Int(sizeofcmds)
                        if headerNeeded > head.count {
                            head = read(archive, entry, limit: headerNeeded)
                        }
                    }
                }
            }
            let inspectedSlices = slices(head)
            guard !inspectedSlices.isEmpty else { continue }

            var metrics = inspectedSlices.map { StreamingSliceMetrics(info: $0, cap: maxVerifySliceCap) }
            let maxNeeded = metrics.map(\.end).max() ?? 0

            if maxNeeded <= head.count {
                for idx in metrics.indices {
                    metrics[idx].consume(chunk: head, chunkStart: 0)
                }
            } else {
                // Stream the archive entry in 64 KiB chunks directly into per-slice accumulators.
                var offset = 0
                do {
                    _ = try archive.extract(entry, bufferSize: 1 << 16, skipCRC32: true) { chunk in
                        for idx in metrics.indices {
                            metrics[idx].consume(chunk: chunk, chunkStart: offset)
                        }
                        offset += chunk.count
                        if offset >= maxNeeded { throw EnoughData() }
                    }
                } catch {
                    // EnoughData or truncated entry: evaluate whatever bytes were streamed.
                }
            }

            let relative = entry.path.hasPrefix("Payload/")
                ? String(entry.path.dropFirst("Payload/".count))
                : entry.path
            let expected = wasEncrypted.first { key, _ in
                matchesRelativePath(relative, expectedKey: key)
            }?.value

            var worstCryptID: UInt32 = 0
            var worstEntropy = 0.0
            var minCodeWords = Int.max
            var inspectedSize = 0
            var unreadableCryptRange = false
            for slice in metrics {
                if slice.cryptid != 0 { worstCryptID = slice.cryptid }
                if slice.requestedCryptSize > 0 && slice.bytesSeen == 0 {
                    unreadableCryptRange = true
                    continue
                }
                let sliceEntropy = slice.entropyValue
                let sliceWords = slice.codeWords
                if sliceEntropy > worstEntropy { worstEntropy = sliceEntropy }
                if sliceWords < minCodeWords { minCodeWords = sliceWords }
                if slice.bytesSeen > inspectedSize { inspectedSize = slice.bytesSeen }
            }
            if minCodeWords == Int.max { minCodeWords = 0 }
            if unreadableCryptRange {
                worstEntropy = max(worstEntropy, 8.0)
                minCodeWords = 0
            }

            let report = FairPlayFileReport(path: relative,
                                            cryptsize: inspectedSize,
                                            entropy: worstEntropy,
                                            codeWords: minCodeWords,
                                            cryptid: worstCryptID,
                                            wasEncrypted: expected != nil)
            files.append(report)
            let (nextTotal, totalOverflow) = total.addingReportingOverflow(Int64(clamping: entry.uncompressedSize))
            total = totalOverflow ? .max : nextTotal
            if worstCryptID != 0 { remaining += 1 }
            if !report.ok || unreadableCryptRange { failures.append(report.path) }
        }

        return FairPlayVerification(files: files, machOCount: files.count,
                                    encryptedRemaining: remaining, failures: failures,
                                    totalBytes: total)
    }
}
