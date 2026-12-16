import Foundation
import ZIPFoundation
import FairPlayCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Progress of one decryption run, for the UI.
struct FairPlayProgress: Sendable {
    let phase: String
    let fraction: Double
    let detail: String
}

/// Collects the C core's per-attempt lines (size, mmap, errno, entropy) via a
/// per-call context pointer so concurrent callers cannot cross-talk logs.
private final class LogCallbackBox {
    let handler: (String) -> Void
    init(_ handler: @escaping (String) -> Void) { self.handler = handler }
}

private let coreLogTrampoline: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = { ctx, message in
    guard let ctx, let message else { return }
    let box = Unmanaged<LogCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.handler(String(cString: message))
}

/// On-device FairPlay (App Store DRM) decryption of an IPA.
///
/// stage in an App Group container (fairplayd refuses data containers) →
/// unpack → place SC_Info beside every encrypted Mach-O → per slice
/// mmap(PROT_READ) + mremap_encrypted(cryptid 2) → check pages, entropy and
/// ARM64 landmarks → patch cryptid to 0 → repack → verify the packed IPA.
enum FairPlayDecryptor {

    struct Outcome: Sendable {
        let outputURL: URL
        let decrypted: Int
        let plain: Int
        let failed: Int
        let machO: Int
        let elapsed: TimeInterval
        let partial: Bool
        let verification: FairPlayVerification?
        /// Files whose kernel call succeeded, whose every page was read back and
        /// whose bytes changed, but which the plausibility rule still rejected.
        /// Zero once the entropy rule is active; non-zero means "the tool said no
        /// to something it actually decrypted", never "FairPlay refused".
        var heuristicRejected = 0
    }

    enum Failure: LocalizedError {
        case noStagingRoot
        case badArchive(String)
        case noPayload
        case alreadyPlain
        case notDecryptable(String)
        case packFailed(String)
        case notEnoughSpace(Int64, Int64)
        case cancelled
        case busy

        var errorDescription: String? {
            switch self {
            case .noStagingRoot:
                return "没有可用的暂存目录：签名缺少 App Group 权限（fairplayd 只接受 App Group 容器）"
            case .badArchive(let detail):
                return "安装包解压失败：\(detail)"
            case .noPayload:
                return "安装包里没有 Payload/*.app"
            case .alreadyPlain:
                return "检查到包内所有 Mach-O 都没有加密（cryptid = 0）"
            case .notDecryptable(let detail):
                return "FairPlay 拒绝了主程序：\(detail)"
            case .packFailed(let detail):
                return "重新打包失败：\(detail)"
            case .notEnoughSpace(let free, let needed):
                return "空间不足：可用 \(free) 字节，需要 \(needed) 字节"
            case .cancelled:
                return "已取消"
            case .busy:
                return "已有解密任务在进行"
            }
        }
    }

    private static let activeLock = NSLock()
    private static var activeDecryptCount = 0

    private static func tryAcquireActive() -> Bool {
        activeLock.lock()
        defer { activeLock.unlock() }
        guard activeDecryptCount == 0 else { return false }
        activeDecryptCount += 1
        return true
    }

    private static func releaseActive() {
        activeLock.lock()
        activeDecryptCount = max(0, activeDecryptCount - 1)
        activeLock.unlock()
    }

    /// Removes orphaned `fpwork-*` staging directories left behind by crashes.
    static func cleanupStaleStaging() {
        activeLock.lock()
        let busy = activeDecryptCount > 0
        activeLock.unlock()
        guard !busy else { return }

        let manager = FileManager.default
        let candidates = [FairPlayEnvironment.groupContainer(), FairPlayEnvironment.bundleStaging()].compactMap { $0 }
        for root in candidates {
            guard let items = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.lastPathComponent.hasPrefix("fpwork-") {
                try? manager.removeItem(at: item)
            }
        }
    }

    /// Staging root: App Group container first, bundle only when explicitly allowed.
    static func stagingRoot(allowBundle: Bool) -> URL? {
        if let group = FairPlayEnvironment.groupContainer() { return group }
        if allowBundle { return FairPlayEnvironment.bundleStaging() }
        return nil
    }

    /// Decrypts `ipaURL` and writes `<name>-decrypted.ipa` into Documents/Decrypted.
    /// Blocking; call from a background task.
    static func decrypt(
        ipaURL: URL,
        allowBundleStaging: Bool = false,
        stripStoreMetadata: Bool = false,
        isCancelled: @Sendable () -> Bool = { false },
        report: (FairPlayProgress) -> Void = { _ in },
        log: @escaping (FairPlayLine) -> Void
    ) throws -> Outcome {
        guard tryAcquireActive() else {
            throw Failure.busy
        }
        defer { releaseActive() }

        guard let rawRoot = stagingRoot(allowBundle: allowBundleStaging) else {
            throw Failure.noStagingRoot
        }
        let root = rawRoot.resolvingSymlinksInPath()
        let manager = FileManager.default
        let started = Date()
        let stem = ipaURL.deletingPathExtension().lastPathComponent
        let work = root.appendingPathComponent("fpwork-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: work) }
        try manager.createDirectory(at: work, withIntermediateDirectories: true)

        let sourceSize = (try? manager.attributesOfItem(atPath: ipaURL.path)[.size] as? Int64) ?? 0
        let maxArchiveEntries = 100_000
        let maxArchiveExpandedBytes: Int64 = 16 * 1024 * 1024 * 1024
        var entryCount = 0
        var declaredUncompressed: Int64 = 0
        let preflightArchive: Archive
        do {
            preflightArchive = try Archive(url: ipaURL, accessMode: .read, pathEncoding: nil)
        } catch {
            throw Failure.badArchive(error.localizedDescription)
        }
        for entry in preflightArchive {
            entryCount += 1
            if entryCount > maxArchiveEntries {
                throw Failure.badArchive("安装包条目数量异常（超过 \(maxArchiveEntries) 上限）")
            }
            guard isSafeZipEntryPath(entry.path) else {
                throw Failure.badArchive("安装包内包含不安全的路径条目")
            }
            if entry.type == .symlink {
                guard entry.compressedSize <= 4096, entry.uncompressedSize <= 4096 else {
                    throw Failure.badArchive("安装包内包含越界符号链接")
                }
                var targetData = Data()
                do {
                    _ = try preflightArchive.extract(entry, bufferSize: 4096, skipCRC32: true) { chunk in
                        guard targetData.count + chunk.count <= 4096 else {
                            throw Failure.badArchive("安装包内包含越界符号链接")
                        }
                        targetData.append(chunk)
                    }
                } catch let failure as Failure {
                    throw failure
                } catch {
                    throw Failure.badArchive("安装包内包含越界符号链接")
                }
                guard let targetPath = String(data: targetData, encoding: .utf8),
                      isSafeRelativeSymlinkTarget(targetPath, fromEntryPath: entry.path) else {
                    throw Failure.badArchive("安装包内包含越界符号链接")
                }
            }
            let entryBytes = Int64(clamping: entry.uncompressedSize)
            let (sum, overflow) = declaredUncompressed.addingReportingOverflow(entryBytes)
            if overflow || sum > maxArchiveExpandedBytes {
                throw Failure.badArchive("解压后体积异常（超过 16 GB 安全上限）")
            }
            declaredUncompressed = sum
        }
        if let capacity = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            let headroom: Int64 = 256 * 1024 * 1024
            let estimateFromArchive = declaredUncompressed > 0
                ? declaredUncompressed.saturatingAdd(sourceSize).saturatingAdd(headroom)
                : sourceSize.saturatingMultiply(3)
            let needed = max(sourceSize.saturatingMultiply(3), estimateFromArchive)
            if capacity < needed {
                log(FairPlayLine(kind: .fail, text: "空间不足：\(capacity) < \(needed)"))
                throw Failure.notEnoughSpace(capacity, needed)
            }
        }

        // 1. unpack into the App Group container
        report(FairPlayProgress(phase: "解包安装包", fraction: 0, detail: ipaURL.lastPathComponent))
        log(FairPlayLine(kind: .phase, text: "UNPACK \(ipaURL.lastPathComponent) (\(sourceSize) B)"))
        do {
            try extractArchiveSafely(preflightArchive, to: work,
                                     maxEntries: maxArchiveEntries,
                                     maxExpandedBytes: maxArchiveExpandedBytes,
                                     isCancelled: isCancelled)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.badArchive(error.localizedDescription)
        }
        if isCancelled() { throw Failure.cancelled }

        let payloadRoot = work.appendingPathComponent("Payload", isDirectory: true)
        let payloadEntries = (try? manager.contentsOfDirectory(atPath: payloadRoot.path)) ?? []
        guard let bundleName = payloadEntries.first(where: { $0.hasSuffix(".app") }) else {
            throw Failure.noPayload
        }
        let appDir = payloadRoot.appendingPathComponent(bundleName, isDirectory: true)
        log(FairPlayLine(kind: .info, text: "payload: \(bundleName)"))

        // 2. inventory + SINF placement
        report(FairPlayProgress(phase: "准备解密", fraction: 0.04, detail: bundleName))
        let inventory = MachOScan.scanTree(appDir)
        var encryptedSlicesByPath: [String: Int] = [:]
        for row in inventory {
            let encrypted = row.slices.filter { $0.cryptid != 0 }
            guard let first = encrypted.first else { continue }
            encryptedSlicesByPath[row.path] = Int(first.cryptsize)
        }
        let sinfFormat = inspectPrimarySinf(appDir: appDir)
        switch sinfFormat {
        case .classicSinf(let size):
            log(FairPlayLine(kind: .info, text: "SINF format: classic sinf (\(size) B)"))
        case .uuidUniversal(let size):
            log(FairPlayLine(kind: .warn, text: "SINF format: UUID universal (\(size) B)"))
        case .other(let tag, let size):
            log(FairPlayLine(kind: .warn, text: "SINF format: unknown '\(tag)' (\(size) B)"))
        case .missing:
            log(FairPlayLine(kind: .warn, text: "SINF format: missing"))
        }
        let replicated = replicateSinf(appDir: appDir, machos: inventory)
        log(FairPlayLine(kind: replicated > 0 ? .info : .warn,
                         text: "SINF placed beside \(replicated) nested binaries"))

        // 3. decrypt every encrypted Mach-O
        let encryptedFiles = inventory.filter { $0.slices.contains { $0.cryptid != 0 } }
        if encryptedFiles.isEmpty {
            log(FairPlayLine(kind: .info, text: "all \(inventory.count) Mach-O files are already plain (cryptid=0)"))
            throw Failure.alreadyPlain
        }
        log(FairPlayLine(kind: .phase,
                         text: "DECRYPT \(encryptedFiles.count) encrypted of \(inventory.count) Mach-O"))
        var decrypted = 0, plain = 0, failed = 0
        var heuristicRejected = 0
        var flagsCleared = 0
        var lastAttempt: String?
        var firstFailure: String?
        let total = max(encryptedFiles.count, 1)
        for (index, row) in encryptedFiles.enumerated() {
            if isCancelled() { throw Failure.cancelled }
            guard let url = safeChildURL(in: appDir, relative: row.path) else {
                failed += 1
                log(FairPlayLine(kind: .fail, text: "unsafe Mach-O path skipped: \(row.path)"))
                continue
            }
            report(FairPlayProgress(phase: "正在解密",
                                    fraction: 0.05 + 0.75 * Double(index) / Double(total),
                                    detail: "\(index + 1)/\(encryptedFiles.count) · \(row.path)"))
            let scratch = url.appendingPathExtension("fpdec")
            try? manager.removeItem(at: scratch)
            var attemptLines: [String] = []
            let logBox = LogCallbackBox { line in
                attemptLines.append(line)
                log(FairPlayLine(kind: .info, text: line.trimmingCharacters(in: .whitespaces)))
            }
            var stats = fp_file_stats_t()
            let status: Int32 = withExtendedLifetime(logBox) {
                let ctx = Unmanaged.passUnretained(logBox).toOpaque()
                return url.path.withCString { input in
                    scratch.path.withCString { output in
                        fp_decrypt_file_ex(input, output, coreLogTrampoline, ctx, &stats)
                    }
                }
            }
            heuristicRejected += Int(stats.heuristic_rejected)
            flagsCleared += Int(stats.slices_plain)
            if isCancelled() {
                try? manager.removeItem(at: scratch)
                throw Failure.cancelled
            }
            let primaryAttempt = attemptLines.last { line in
                let lower = line.lowercased()
                return (lower.contains("cryptid2") || lower.contains("cid2")) && !lower.contains("exec")
            }
            lastAttempt = primaryAttempt ?? attemptLines.last
            switch status {
            case 0:
                var replaced = false
                do {
                    _ = try manager.replaceItemAt(url, withItemAt: scratch)
                    replaced = true
                } catch {
                    if (try? manager.removeItem(at: url)) != nil,
                       (try? manager.moveItem(at: scratch, to: url)) != nil {
                        replaced = true
                    }
                }
                if replaced {
                    // A file whose only "encryption" was a set flag had nothing to
                    // decrypt: report it as already plain, not as a decryption.
                    if stats.slices_ok == 0 && stats.slices_plain > 0 {
                        plain += 1
                        log(FairPlayLine(kind: .info, text: "flag cleared (cryptsize=0) \(row.path)"))
                    } else {
                        decrypted += 1
                        log(FairPlayLine(kind: .ok, text: "decrypted \(row.path)"))
                    }
                } else {
                    try? manager.removeItem(at: scratch)
                    failed += 1
                    log(FairPlayLine(kind: .fail, text: "replace failed \(row.path)"))
                }
            case 1:
                try? manager.removeItem(at: scratch)
                plain += 1
            default:
                try? manager.removeItem(at: scratch)
                failed += 1
                if firstFailure == nil { firstFailure = lastAttempt }
                let detail = lastAttempt.map { " — \($0)" } ?? ""
                log(FairPlayLine(kind: .fail, text: "FairPlay refused \(row.path)\(detail)"))
            }
        }
        plain += inventory.count - encryptedFiles.count
        if isCancelled() { throw Failure.cancelled }
        if flagsCleared > 0 {
            log(FairPlayLine(kind: .info,
                             text: "flags cleared on \(flagsCleared) slice(s) with cryptsize=0 (no plaintext to produce)"))
        }
        if heuristicRejected > 0 {
            // Never described as "FairPlay refused": the kernel did the work.
            log(FairPlayLine(kind: .warn,
                             text: "plausibility check rejected \(heuristicRejected) slice(s): mremap ok, "
                                 + "every page read back, bytes changed — see verdict new=/legacy= in the lines above"))
        }

        // 4. quick on-disk check before packing
        let after = MachOScan.scanTree(appDir)
        let stillEncrypted = after.flatMap(\.slices).filter { $0.cryptid != 0 }.count
        log(FairPlayLine(kind: stillEncrypted == 0 ? .ok : .fail,
                         text: "prepack: \(after.count) Mach-O, \(stillEncrypted) still encrypted"))

        guard decrypted > 0 || flagsCleared > 0 else {
            throw Failure.notDecryptable(diagnose(firstFailure: firstFailure,
                                                 failed: failed, stillEncrypted: stillEncrypted))
        }
        if isCancelled() { throw Failure.cancelled }

        // 5. repack
        report(FairPlayProgress(phase: "重新打包", fraction: 0.82, detail: "\(stem).ipa"))
        log(FairPlayLine(kind: .phase, text: "PACK"))
        let outDir = FairPlayEnvironment.documentsDirectory.appendingPathComponent("Decrypted", isDirectory: true)
        try? manager.createDirectory(at: outDir, withIntermediateDirectories: true)
        let partial = failed > 0 || stillEncrypted > 0
        let suffix = partial ? "-PARTIAL" : "-decrypted"
        let output = outDir.appendingPathComponent("\(stem)\(suffix).ipa")
        let temp = outDir.appendingPathComponent("\(stem)\(suffix).ipa.tmp")
        try? manager.removeItem(at: temp)
        let omittedEntries: Int
        do {
            omittedEntries = try pack(directory: work, to: temp,
                                      stripStoreMetadata: stripStoreMetadata,
                                      omitSCInfo: stripStoreMetadata && !partial,
                                      isCancelled: isCancelled)
        } catch let failure as Failure {
            try? manager.removeItem(at: temp)
            throw failure
        } catch {
            try? manager.removeItem(at: temp)
            throw Failure.packFailed(error.localizedDescription)
        }
        if stripStoreMetadata && omittedEntries > 0 {
            let scope = partial
                ? "META-INF, iTunesMetadata.plist (SC_Info kept for partial output)"
                : "META-INF, iTunesMetadata.plist, SC_Info"
            log(FairPlayLine(kind: .info, text: "stripped \(omittedEntries) store/account metadata entries (\(scope))"))
        }
        if isCancelled() {
            try? manager.removeItem(at: temp)
            throw Failure.cancelled
        }
        do {
            if manager.fileExists(atPath: output.path) {
                _ = try manager.replaceItemAt(output, withItemAt: temp)
            } else {
                try manager.moveItem(at: temp, to: output)
            }
        } catch {
            try? manager.removeItem(at: temp)
            throw Failure.packFailed(error.localizedDescription)
        }
        let size = (try? manager.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        log(FairPlayLine(kind: .ok, text: "wrote \(output.lastPathComponent) (\(size) B)"))

        // 6. verify the artefact that is actually exported
        report(FairPlayProgress(phase: "校验产物", fraction: 0.92, detail: "检查 cryptid 与代码熵"))
        var verification: FairPlayVerification?
        do {
            let result = try FairPlayVerifier.verify(ipa: output, wasEncrypted: encryptedSlicesByPath)
            verification = result
            let entropyRange = result.files.filter(\.wasEncrypted).prefix(3)
                .map { String(format: "%.2f", $0.entropy) }.joined(separator: "/")
            log(FairPlayLine(kind: result.isClean ? .ok : .fail,
                             text: "verify: \(result.summary)" + (entropyRange.isEmpty ? "" : " · entropy \(entropyRange)")))
            for failure in result.failures.prefix(8) {
                log(FairPlayLine(kind: .fail, text: "verify failed: \(failure)"))
            }
        } catch {
            log(FairPlayLine(kind: .warn, text: "verify skipped: \(error.localizedDescription)"))
        }

        report(FairPlayProgress(phase: "完成", fraction: 1, detail: output.lastPathComponent))
        return Outcome(outputURL: output, decrypted: decrypted, plain: plain, failed: failed,
                       machO: after.count, elapsed: Date().timeIntervalSince(started),
                       partial: partial || !(verification?.isClean ?? true), verification: verification,
                       heuristicRejected: heuristicRejected)
    }

    // MARK: - helpers

    /// Turns the C core's failure line into something the user can act on.
    ///
    /// Only the main path's errno (`…cid2…`) is allowed to produce a conclusion:
    /// the `READ|EXEC/cryptid1` fallback always fails with mmap EPERM on an
    /// unentitled process, and reading that as "no key for this account" is what
    /// used to send users on a pointless App Store detour.
    private static func diagnose(firstFailure: String?, failed: Int, stillEncrypted: Int) -> String {
        var text = "\(failed) 个文件失败，\(stillEncrypted) 个切片仍加密"
        guard let raw = firstFailure else { return text }
        let line = raw.trimmingCharacters(in: .whitespaces)
        let lower = line.lowercased()
        let mainPath = (lower.contains("cryptid2") || lower.contains("cid2")) && !lower.contains("exec")
        if mainPath && (lower.contains("not permitted") || lower.contains("permission denied")) {
            // The most common cause by far, and the only one the user can fix:
            // the account that downloaded the app was never signed into the
            // system App Store on this device, so fairplayd holds no key.
            text = "这台设备没有该 Apple 账号的解密授权，系统拒绝了 FairPlay 解密。\n\n"
                + "请用下载这个应用时所用的 Apple 账号登录一次系统「App Store」"
                + "（打开 App Store → 右上角头像 → 登录；或 设置 → 你的名字 → 媒体与购买项目），"
                + "然后回到这里重新解密。\n"
                + "同一个 Apple 账号在这台设备上登录过一次即可，授权会保存在本机，之后可重复使用。"
            return text
        }
        text += "\n内核返回：\(line)"
        if mainPath, lower.contains("cannot allocate memory") {
            text += "\n系统无法为该授权建立 FairPlay 上下文（ENOMEM），不等于账号或授权有问题。"
        } else if lower.contains("invalid argument") {
            text += "\n映射参数被拒绝：请确认包内有与二进制同名的 SC_Info/<名称>.sinf。"
        }
        return text
    }

    /// Streams archive entries into `work` while enforcing entry count, path/symlink
    /// containment, and actual decompressed byte totals against zip bombs.
    private static func extractArchiveSafely(
        _ archive: Archive,
        to work: URL,
        maxEntries: Int,
        maxExpandedBytes: Int64,
        isCancelled: () -> Bool
    ) throws {
        let manager = FileManager.default
        var extractedEntries = 0
        var actualExpandedBytes: Int64 = 0

        for entry in archive {
            if isCancelled() { throw Failure.cancelled }
            extractedEntries += 1
            if extractedEntries > maxEntries {
                throw Failure.badArchive("安装包条目数量异常（超过 \(maxEntries) 上限）")
            }
            guard isSafeZipEntryPath(entry.path) else {
                throw Failure.badArchive("安装包内包含不安全的路径条目")
            }
            var normalized = entry.path
            while normalized.contains("//") {
                normalized = normalized.replacingOccurrences(of: "//", with: "/")
            }
            if normalized.hasSuffix("/") {
                normalized.removeLast()
            }
            guard let destination = safeChildURL(in: work, relative: normalized) else {
                throw Failure.badArchive("安装包内包含不安全的路径条目")
            }
            let rawPerms = (entry.fileAttributes[.posixPermissions] as? NSNumber)?.uint16Value

            switch entry.type {
            case .directory:
                try manager.createDirectory(at: destination, withIntermediateDirectories: true)
                if let rawPerms {
                    let dirPerms = (rawPerms & 0o777) | 0o700
                    try? manager.setAttributes([.posixPermissions: NSNumber(value: dirPerms)], ofItemAtPath: destination.path)
                }

            case .symlink:
                guard entry.compressedSize <= 4096, entry.uncompressedSize <= 4096 else {
                    throw Failure.badArchive("安装包内包含越界符号链接")
                }
                var targetData = Data()
                _ = try archive.extract(entry, bufferSize: 4096, skipCRC32: true) { chunk in
                    guard targetData.count + chunk.count <= 4096 else {
                        throw Failure.badArchive("安装包内包含越界符号链接")
                    }
                    targetData.append(chunk)
                }
                guard let targetPath = String(data: targetData, encoding: .utf8),
                      isSafeRelativeSymlinkTarget(targetPath, fromEntryPath: entry.path) else {
                    throw Failure.badArchive("安装包内包含越界符号链接")
                }
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard safeChildURL(in: work, relative: normalized) != nil else {
                    throw Failure.badArchive("安装包内包含不安全的路径条目")
                }
                if let attrs = try? manager.attributesOfItem(atPath: destination.path),
                   (attrs[.type] as? FileAttributeType) != .typeDirectory {
                    try manager.removeItem(at: destination)
                }
                try manager.createSymbolicLink(atPath: destination.path, withDestinationPath: targetPath)

            case .file:
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard safeChildURL(in: work, relative: normalized) != nil else {
                    throw Failure.badArchive("安装包内包含不安全的路径条目")
                }
                if let attrs = try? manager.attributesOfItem(atPath: destination.path),
                   (attrs[.type] as? FileAttributeType) != .typeDirectory {
                    try manager.removeItem(at: destination)
                }
                let fileMode = mode_t(((rawPerms ?? 0o644) & 0o777) | 0o600)
                let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, fileMode)
                guard fd >= 0 else {
                    throw Failure.badArchive("写入文件失败：\(String(cString: strerror(errno)))")
                }
                defer { close(fd) }
                _ = try archive.extract(entry, bufferSize: 65536) { chunk in
                    if isCancelled() { throw Failure.cancelled }
                    let (nextTotal, overflow) = actualExpandedBytes.addingReportingOverflow(Int64(chunk.count))
                    if overflow || nextTotal > maxExpandedBytes {
                        throw Failure.badArchive("解压后体积异常（超过 16 GB 安全上限）")
                    }
                    actualExpandedBytes = nextTotal
                    guard !chunk.isEmpty else { return }
                    try chunk.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var offset = 0
                        while offset < raw.count {
                            let written = write(fd, base.advanced(by: offset), raw.count - offset)
                            if written < 0 {
                                if errno == EINTR { continue }
                                throw Failure.badArchive("写入文件失败：\(String(cString: strerror(errno)))")
                            }
                            if written == 0 {
                                throw Failure.badArchive("写入文件失败：short write")
                            }
                            offset += written
                        }
                    }
                }
                _ = fchmod(fd, fileMode)
            }
        }
    }

    /// Rejects Zip-Slip entry names (including multi-slash `//../` bypasses) before extraction
    /// so archive safety holds regardless of the linked ZIPFoundation minor version.
    static func isSafeZipEntryPath(_ rawPath: String) -> Bool {
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("/"),
              !rawPath.contains("\\"),
              !rawPath.contains("\0") else { return false }
        var normalized = rawPath
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        if normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return false }
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func isSafeRelativeSymlinkTarget(_ linkTarget: String, fromEntryPath entryPath: String) -> Bool {
        guard !linkTarget.isEmpty,
              !linkTarget.hasPrefix("/"),
              !linkTarget.contains("\\"),
              !linkTarget.contains("\0"),
              isSafeZipEntryPath(entryPath) else { return false }
        var depth = entryPath.split(separator: "/").dropLast().count
        var collapsed = linkTarget
        while collapsed.contains("//") {
            collapsed = collapsed.replacingOccurrences(of: "//", with: "/")
        }
        for part in collapsed.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if depth == 0 { return false }
                depth -= 1
            } else {
                depth += 1
            }
        }
        return true
    }

    /// Resolves `relative` strictly inside `root` while rejecting `..`, empty segments,
    /// and any symbolic link along the path chain.
    static func safeChildURL(in root: URL, relative: String) -> URL? {
        guard PackageService.isSafeArchivePath(relative) else { return nil }
        let manager = FileManager.default
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        var current = canonicalRoot
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            current = current.appendingPathComponent(part)
            if let attrs = try? manager.attributesOfItem(atPath: current.path),
               (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                return nil
            }
        }
        let resolvedParent = current.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard resolvedParent.path == canonicalRoot.path || resolvedParent.path.hasPrefix(rootPrefix) else {
            return nil
        }
        let candidatePath = resolvedParent.appendingPathComponent(current.lastPathComponent).standardizedFileURL.path
        guard candidatePath.hasPrefix(rootPrefix) else { return nil }
        return current
    }

    enum SinfContainerFormat: Equatable, Sendable {
        case classicSinf(Int)
        case uuidUniversal(Int)
        case other(String, Int)
        case missing
    }

    /// Inspects the top-level MP4 atom tag of the app's primary SINF (`sinf` vs `UUID`).
    static func inspectPrimarySinf(appDir: URL) -> SinfContainerFormat {
        guard let manifestURL = safeChildURL(in: appDir, relative: "SC_Info/Manifest.plist"),
              let manifestData = try? Data(contentsOf: manifestURL),
              let plist = try? PropertyListSerialization.propertyList(from: manifestData, format: nil),
              let manifest = plist as? [String: Any],
              let sources = manifest["SinfPaths"] as? [String],
              let first = sources.first,
              let sourceURL = safeChildURL(in: appDir, relative: first),
              let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let handle = try? FileHandle(forReadingFrom: sourceURL) else {
            return .missing
        }
        defer { try? handle.close() }
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard let header = try? handle.read(upToCount: 8), header.count >= 8 else {
            return .other("short", fileSize)
        }
        let tag = String(bytes: header[4..<8], encoding: .isoLatin1) ?? ""
        if tag == "sinf" { return .classicSinf(fileSize) }
        if tag == "UUID" { return .uuidUniversal(fileSize) }
        return .other(tag, fileSize)
    }

    /// fairplayd resolves the license as `<dir>/SC_Info/<name>.sinf` next to the
    /// binary, so every encrypted Mach-O needs one. A store IPA ships a single
    /// SINF plus `SinfReplicationPaths`; installd would fan it out, here the
    /// replication is done explicitly and then checked against the real tree,
    /// because nested `PlugIns`/`Frameworks` paths often differ from the
    /// manifest's historical `Extensions/...` spelling.
    @discardableResult
    static func replicateSinf(appDir: URL, machos: [(path: String, slices: [MachOScan.SliceInfo])]) -> Int {
        let manager = FileManager.default
        guard let manifestURL = safeChildURL(in: appDir, relative: "SC_Info/Manifest.plist"),
              let data = try? Data(contentsOf: manifestURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let manifest = plist as? [String: Any],
              let sources = manifest["SinfPaths"] as? [String],
              let first = sources.first,
              let sourceURL = safeChildURL(in: appDir, relative: first) else { return 0 }
        let sourceValues = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard sourceValues?.isRegularFile == true, sourceValues?.isSymbolicLink != true else { return 0 }

        var copied = 0
        for relative in (manifest["SinfReplicationPaths"] as? [String] ?? []) {
            guard relative.lowercased().hasSuffix(".sinf"),
                  let destination = safeChildURL(in: appDir, relative: relative),
                  !manager.fileExists(atPath: destination.path) else { continue }
            try? manager.createDirectory(at: destination.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
            guard safeChildURL(in: appDir, relative: relative) != nil else { continue }
            if (try? manager.copyItem(at: sourceURL, to: destination)) != nil { copied += 1 }
        }

        for macho in machos where macho.slices.contains(where: { $0.cryptid != 0 }) {
            guard let binary = safeChildURL(in: appDir, relative: macho.path) else { continue }
            let name = binary.lastPathComponent
            let parentRelative = (macho.path as NSString).deletingLastPathComponent
            let sinfRelative = parentRelative.isEmpty
                ? "SC_Info/\(name).sinf"
                : "\(parentRelative)/SC_Info/\(name).sinf"
            guard let sinf = safeChildURL(in: appDir, relative: sinfRelative),
                  !manager.fileExists(atPath: sinf.path) else { continue }
            try? manager.createDirectory(at: sinf.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
            guard safeChildURL(in: appDir, relative: sinfRelative) != nil else { continue }
            if (try? manager.copyItem(at: sourceURL, to: sinf)) != nil { copied += 1 }
        }
        return copied
    }

    /// Returns true when `relativePath` inside an unpacked IPA should be omitted
    /// during repacking to avoid leaking Store / Apple Account identifiers.
    static func shouldOmitOnPack(relativePath: String, stripStoreMetadata: Bool, omitSCInfo: Bool) -> Bool {
        guard stripStoreMetadata else { return false }
        let parts = relativePath.split(separator: "/").map(String.init)
        guard let first = parts.first else { return false }
        if first.caseInsensitiveCompare("META-INF") == .orderedSame { return true }
        if parts.count == 1 && first.caseInsensitiveCompare("iTunesMetadata.plist") == .orderedSame { return true }
        if parts.contains(where: { $0.caseInsensitiveCompare("_MASReceipt") == .orderedSame }) { return true }
        if omitSCInfo && parts.contains(where: { $0.caseInsensitiveCompare("SC_Info") == .orderedSame }) { return true }
        return false
    }

    @discardableResult
    private static func pack(directory: URL, to output: URL,
                             stripStoreMetadata: Bool = false,
                             omitSCInfo: Bool = false,
                             isCancelled: @Sendable () -> Bool = { false }) throws -> Int {
        let manager = FileManager.default
        try? manager.removeItem(at: output)
        let archive = try Archive(url: output, accessMode: .create)
        guard let walker = manager.enumerator(at: directory,
                                             includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                             options: []) else {
            throw Failure.packFailed("cannot enumerate \(directory.lastPathComponent)")
        }
        let basePath = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let basePrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        var omitted = 0
        for case let url as URL in walker {
            if isCancelled() { throw Failure.cancelled }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                walker.skipDescendants()
                continue
            }
            let itemPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard itemPath.hasPrefix(basePrefix) else { continue }
            let relative = String(itemPath.dropFirst(basePrefix.count))
            if shouldOmitOnPack(relativePath: relative, stripStoreMetadata: stripStoreMetadata, omitSCInfo: omitSCInfo) {
                if values?.isDirectory == true {
                    walker.skipDescendants()
                }
                omitted += 1
                continue
            }
            guard values?.isDirectory != true else { continue }
            guard PackageService.isSafeArchivePath(relative) else { continue }
            try archive.addEntry(with: relative, fileURL: url, compressionMethod: .deflate)
        }
        return omitted
    }

    /// IPAs available in the app's Documents directory, newest first.
    static func candidateIPAs() -> [URL] {
        let manager = FileManager.default
        let documents = FairPlayEnvironment.documentsDirectory
        let entries = (try? manager.contentsOfDirectory(at: documents,
                                                        includingPropertiesForKeys: [.contentModificationDateKey],
                                                        options: [.skipsHiddenFiles])) ?? []
        return entries
            .filter { $0.pathExtension.lowercased() == "ipa" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }
    }
}

private extension Int64 {
    func saturatingAdd(_ other: Int64) -> Int64 {
        let (result, overflow) = addingReportingOverflow(other)
        return overflow ? (other >= 0 ? .max : .min) : result
    }

    func saturatingMultiply(_ other: Int64) -> Int64 {
        let (result, overflow) = multipliedReportingOverflow(by: other)
        return overflow ? ((self >= 0) == (other >= 0) ? .max : .min) : result
    }
}
