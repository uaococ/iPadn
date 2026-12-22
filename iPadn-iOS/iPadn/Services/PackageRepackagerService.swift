import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ZIPFoundation

/// Lightweight lossless IPA repackager for unencrypted / decrypted packages.
/// Creates a brand-new IPA copy (never mutates the source file), supporting:
/// - Removing PlugIns / Extensions (saves free signing 3 App ID quota)
/// - Removing Watch / AppClips bundles
/// - Enabling Files app document sharing (`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`)
/// - Disabling iOS 26+ Liquid Glass (`UIDesignRequiresCompatibility`), removing `UISupportedDevices`,
///   enabling iPad multitasking (`UIRequiresFullScreen = false`) and ProMotion (`CADisableMinimumFrameDurationOnPhone`)
/// - Replacing the primary App Icon with a custom square image
/// - Overriding display name, Bundle ID, marketing/build version, and MinimumOSVersion
enum PackageRepackagerService {
    struct Summary: Equatable, Sendable {
        var displayName: String
        var bundleID: String
        var version: String
        var buildVersion: String
        var minimumOS: String
        var extensionCount: Int
        var extensionBytes: Int64
        var hasWatchOrClip: Bool
        var watchOrClipBytes: Int64
        var fileSharingEnabled: Bool
        var hasSupportedDevices: Bool
        var liquidGlassDisabled: Bool
        var requiresFullScreen: Bool
        var highRefreshEnabled: Bool
        var sourceBytes: Int64
    }

    struct Options: Equatable, Sendable {
        var removeExtensions: Bool = false
        var removeWatchOrClip: Bool = false
        var enableFileSharing: Bool = false
        var disableLiquidGlass: Bool = false
        var removeSupportedDevices: Bool = false
        var enableIPadMultitasking: Bool = false
        var enableHighRefreshRate: Bool = false
        var customDisplayName: String = ""
        var customBundleID: String = ""
        var customVersion: String = ""
        var customBuildVersion: String = ""
        var customMinimumOS: String = ""
        var customIconData: Data? = nil

        var hasAnyModification: Bool {
            removeExtensions
                || removeWatchOrClip
                || enableFileSharing
                || disableLiquidGlass
                || removeSupportedDevices
                || enableIPadMultitasking
                || enableHighRefreshRate
                || customIconData != nil
                || !customDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !customBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !customVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !customBuildVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !customMinimumOS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    struct Result: Equatable, Sendable {
        var outputURL: URL
        var outputFilename: String
        var sourceBytes: Int64
        var outputBytes: Int64
        var removedEntryCount: Int
        var elapsed: TimeInterval
    }

    enum RepackageError: LocalizedError {
        case noChangesSelected
        case invalidIPA
        case invalidBundleID
        case invalidMinimumOS
        case invalidIcon
        case unsafeArchive(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .noChangesSelected:
                return AppText.text("请至少选择一项裁剪或修改项。")
            case .invalidIPA:
                return AppText.text("这不是有效的 IPA 安装包。")
            case .invalidBundleID:
                return AppText.text("Bundle ID 格式无效，仅支持英文字母、数字、连字符与点号（例如 com.example.app）。")
            case .invalidMinimumOS:
                return AppText.text("最低系统版本格式无效，请输入如 16.0 或 17.4。")
            case .invalidIcon:
                return AppText.text("所选图标图片无效或已损坏，请重新选择图片。")
            case .unsafeArchive(let detail):
                return AppText.text("安装包结构异常，已中止处理（\(detail)）。")
            case .writeFailed(let detail):
                return AppText.text("生成新安装包失败：\(detail)")
            }
        }
    }

    private static let maxInMemoryEntryBytes = 4 * 1024 * 1024
    private static let maxSingleEntryBytes: UInt64 = 4 * 1024 * 1024 * 1024
    private static let maxCumulativeBytes: UInt64 = 8 * 1024 * 1024 * 1024

    static func inspect(_ sourceURL: URL) throws -> Summary {
        let archive = try Archive(url: sourceURL, accessMode: .read)
        guard let mainInfo = archive.first(where: { isMainInfoPlist($0.path) }) else {
            throw RepackageError.invalidIPA
        }
        let prefix = String(mainInfo.path.dropLast("Info.plist".count))
        let plistData = try extractSmall(mainInfo, from: archive, limit: 4 * 1024 * 1024)
        guard let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw RepackageError.invalidIPA
        }
        let metadata: [String: Any] = archive["iTunesMetadata.plist"].flatMap { entry in
            guard let data = try? extractSmall(entry, from: archive, limit: 2 * 1024 * 1024) else { return nil }
            return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        } ?? [:]
        let localizedName = PackageService.localizedBundleDisplayName(
            in: archive,
            appPrefix: prefix,
            basePlist: plist,
            metadata: metadata
        )
        let fallbackName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? sourceURL.deletingPathExtension().lastPathComponent
        let displayName = localizedName.isEmpty ? fallbackName : localizedName
        let bundleID = (plist["CFBundleIdentifier"] as? String) ?? ""
        let version = (plist["CFBundleShortVersionString"] as? String) ?? ""
        let buildVersion = (plist["CFBundleVersion"] as? String) ?? ""
        let minimumOS = (plist["MinimumOSVersion"] as? String) ?? ""
        let fileSharingEnabled = (plist["UIFileSharingEnabled"] as? Bool) == true
        let hasSupportedDevices = (plist["UISupportedDevices"] as? [Any]).map { !$0.isEmpty } ?? false
        let liquidGlassDisabled = (plist["UIDesignRequiresCompatibility"] as? Bool) == true
        let requiresFullScreen = (plist["UIRequiresFullScreen"] as? Bool) == true
        let highRefreshEnabled = (plist["CADisableMinimumFrameDurationOnPhone"] as? Bool) == true

        var extensionBundles = Set<String>()
        var extensionBytes: Int64 = 0
        var hasWatchOrClip = false
        var watchOrClipBytes: Int64 = 0
        for entry in archive where entry.path.hasPrefix(prefix) {
            let rel = String(entry.path.dropFirst(prefix.count))
            if isExtensionPath(rel) {
                let parts = rel.split(separator: "/")
                if parts.count >= 2, parts[1].hasSuffix(".appex") {
                    extensionBundles.insert("\(parts[0])/\(parts[1])")
                }
                if entry.type == .file {
                    extensionBytes = extensionBytes.addingReportingOverflow(Int64(clamping: entry.compressedSize)).partialValue
                }
            } else if isWatchOrClipPath(rel) {
                hasWatchOrClip = true
                if entry.type == .file {
                    watchOrClipBytes = watchOrClipBytes.addingReportingOverflow(Int64(clamping: entry.compressedSize)).partialValue
                }
            }
        }
        let sourceBytes = ((try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        return Summary(
            displayName: displayName,
            bundleID: bundleID,
            version: version,
            buildVersion: buildVersion,
            minimumOS: minimumOS,
            extensionCount: extensionBundles.count,
            extensionBytes: extensionBytes,
            hasWatchOrClip: hasWatchOrClip,
            watchOrClipBytes: watchOrClipBytes,
            fileSharingEnabled: fileSharingEnabled,
            hasSupportedDevices: hasSupportedDevices,
            liquidGlassDisabled: liquidGlassDisabled,
            requiresFullScreen: requiresFullScreen,
            highRefreshEnabled: highRefreshEnabled,
            sourceBytes: sourceBytes
        )
    }

    static func validateOptions(_ options: Options) throws {
        guard options.hasAnyModification else { throw RepackageError.noChangesSelected }
        let bundleID = options.customBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bundleID.isEmpty {
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-")
            guard bundleID.unicodeScalars.allSatisfy({ allowed.contains($0) }),
                  !bundleID.hasPrefix("."), !bundleID.hasSuffix("."), !bundleID.contains(".."),
                  bundleID.contains(".") else {
                throw RepackageError.invalidBundleID
            }
        }
        let minOS = options.customMinimumOS.trimmingCharacters(in: .whitespacesAndNewlines)
        if !minOS.isEmpty {
            let parts = minOS.split(separator: ".", omittingEmptySubsequences: false)
            guard (2...3).contains(parts.count),
                  parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
                throw RepackageError.invalidMinimumOS
            }
        }
    }

    static func repackage(
        sourceURL: URL,
        options: Options,
        progress: @Sendable (Double, String) -> Void
    ) throws -> Result {
        let started = Date()
        try validateOptions(options)

        let customName = options.customDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let customBundleID = options.customBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let customVersion = options.customVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let customBuildVersion = options.customBuildVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let customMinOS = options.customMinimumOS.trimmingCharacters(in: .whitespacesAndNewlines)

        let generatedIcons: [(filename: String, data: Data)]
        if let rawIcon = options.customIconData {
            generatedIcons = try buildCustomIconPNGs(from: rawIcon)
        } else {
            generatedIcons = []
        }

        let sourceArchive = try Archive(url: sourceURL, accessMode: .read)
        guard let mainInfoEntry = sourceArchive.first(where: { isMainInfoPlist($0.path) }) else {
            throw RepackageError.invalidIPA
        }
        let appPrefix = String(mainInfoEntry.path.dropLast("Info.plist".count))
        let rawPlistData = try extractSmall(mainInfoEntry, from: sourceArchive, limit: 4 * 1024 * 1024)
        var plistFormat: PropertyListSerialization.PropertyListFormat = .binary
        guard var mainPlist = try PropertyListSerialization.propertyList(
            from: rawPlistData,
            options: [],
            format: &plistFormat
        ) as? [String: Any] else {
            throw RepackageError.invalidIPA
        }

        let originalName = (mainPlist["CFBundleDisplayName"] as? String)
            ?? (mainPlist["CFBundleName"] as? String)
            ?? sourceURL.deletingPathExtension().lastPathComponent
        let version = (mainPlist["CFBundleShortVersionString"] as? String) ?? ""

        var plistModified = false
        if options.enableFileSharing {
            mainPlist["UIFileSharingEnabled"] = true
            mainPlist["LSSupportsOpeningDocumentsInPlace"] = true
            plistModified = true
        }
        if options.disableLiquidGlass {
            mainPlist["UIDesignRequiresCompatibility"] = true
            plistModified = true
        }
        if options.removeSupportedDevices {
            mainPlist.removeValue(forKey: "UISupportedDevices")
            plistModified = true
        }
        if options.enableIPadMultitasking {
            mainPlist["UIRequiresFullScreen"] = false
            plistModified = true
        }
        if options.enableHighRefreshRate {
            mainPlist["CADisableMinimumFrameDurationOnPhone"] = true
            plistModified = true
        }
        if !customName.isEmpty {
            mainPlist["CFBundleDisplayName"] = customName
            plistModified = true
        }
        if !customBundleID.isEmpty {
            mainPlist["CFBundleIdentifier"] = customBundleID
            plistModified = true
        }
        if !customVersion.isEmpty {
            mainPlist["CFBundleShortVersionString"] = customVersion
            plistModified = true
        }
        if !customBuildVersion.isEmpty {
            mainPlist["CFBundleVersion"] = customBuildVersion
            plistModified = true
        }
        if !customMinOS.isEmpty {
            mainPlist["MinimumOSVersion"] = customMinOS
            plistModified = true
        }
        if !generatedIcons.isEmpty {
            let phoneFiles = ["iPadnCustomIcon60x60"]
            let padFiles = ["iPadnCustomIcon60x60", "iPadnCustomIcon76x76", "iPadnCustomIcon83.5x83.5"]
            var phoneIcons = (mainPlist["CFBundleIcons"] as? [String: Any]) ?? [:]
            phoneIcons["CFBundlePrimaryIcon"] = [
                "CFBundleIconFiles": phoneFiles,
                "UIPrerenderedIcon": true
            ]
            mainPlist["CFBundleIcons"] = phoneIcons
            var padIcons = (mainPlist["CFBundleIcons~ipad"] as? [String: Any]) ?? [:]
            padIcons["CFBundlePrimaryIcon"] = [
                "CFBundleIconFiles": padFiles,
                "UIPrerenderedIcon": true
            ]
            mainPlist["CFBundleIcons~ipad"] = padIcons
            mainPlist.removeValue(forKey: "CFBundleIconName")
            plistModified = true
        }

        let updatedMainPlistData: Data? = plistModified
            ? try PropertyListSerialization.data(fromPropertyList: mainPlist, format: plistFormat, options: 0)
            : nil

        let fm = FileManager.default
        let outDir = fm.temporaryDirectory
            .appendingPathComponent("RepackagedIPAs", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let baseStem = PackageService.safeName(customName.isEmpty ? originalName : customName)
        let effectiveVersion = customVersion.isEmpty ? version : customVersion
        let versionPart = effectiveVersion.isEmpty ? "" : "_\(PackageService.safeName(effectiveVersion))"
        let outputFilename = "\(baseStem)\(versionPart)_custom.ipa"
        let outputURL = outDir.appendingPathComponent(outputFilename)

        let entries = Array(sourceArchive)
        let totalCount = max(entries.count, 1)
        var removedCount = 0
        var cumulativeBytes: UInt64 = 0

        let generatedIconPaths = Set(generatedIcons.map { appPrefix + $0.filename })

        do {
            let destinationArchive = try Archive(url: outputURL, accessMode: .create)
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                if index == 0 || index % 32 == 0 || index == entries.count - 1 {
                    let fraction = Double(index + 1) / Double(totalCount)
                    progress(fraction, AppText.text("正在重新打包（\(index + 1)/\(totalCount)）"))
                }
                guard isSafeEntryPath(entry.path) else {
                    throw RepackageError.unsafeArchive(entry.path)
                }
                if entry.type == .symlink {
                    continue
                }
                if generatedIconPaths.contains(entry.path) {
                    continue
                }
                if shouldOmitEntry(path: entry.path, appPrefix: appPrefix, options: options) {
                    removedCount += 1
                    continue
                }
                if entry.type == .directory {
                    continue
                }
                if entry.path == mainInfoEntry.path, let updatedMainPlistData {
                    let attrs = entry.fileAttributes
                    let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value
                    let modDate = (attrs[.modificationDate] as? Date) ?? Date()
                    try addData(updatedMainPlistData, to: destinationArchive, path: entry.path, modificationDate: modDate, permissions: perms)
                    continue
                }
                if !customName.isEmpty && isLocalizedInfoPlistStrings(path: entry.path, appPrefix: appPrefix) {
                    if let updatedStrings = try? rewriteLocalizedDisplayName(entry: entry, from: sourceArchive, newName: customName) {
                        let attrs = entry.fileAttributes
                        let perms = (attrs[.posixPermissions] as? NSNumber)?.uint16Value
                        let modDate = (attrs[.modificationDate] as? Date) ?? Date()
                        try addData(updatedStrings, to: destinationArchive, path: entry.path, modificationDate: modDate, permissions: perms)
                        continue
                    }
                }
                cumulativeBytes = try copyEntry(entry, from: sourceArchive, to: destinationArchive, cumulativeBytes: cumulativeBytes)
            }
            for icon in generatedIcons {
                try addData(icon.data, to: destinationArchive, path: appPrefix + icon.filename)
            }
        } catch {
            try? fm.removeItem(at: outDir)
            throw error
        }

        let sourceBytes = ((try? fm.attributesOfItem(atPath: sourceURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        let outputBytes = ((try? fm.attributesOfItem(atPath: outputURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        progress(1.0, AppText.text("重新打包完成"))
        return Result(
            outputURL: outputURL,
            outputFilename: outputFilename,
            sourceBytes: sourceBytes,
            outputBytes: outputBytes,
            removedEntryCount: removedCount,
            elapsed: Date().timeIntervalSince(started)
        )
    }

    // MARK: - Helpers

    private static func buildCustomIconPNGs(from rawData: Data) throws -> [(filename: String, data: Data)] {
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw RepackageError.invalidIcon
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= 16_384, height <= 16_384 else {
            throw RepackageError.invalidIcon
        }
        let side = min(width, height)
        let cropRect = CGRect(x: (width - side) / 2, y: (height - side) / 2, width: side, height: side)
        let square = cgImage.cropping(to: cropRect) ?? cgImage

        let specs: [(String, Int)] = [
            ("iPadnCustomIcon60x60@2x.png", 120),
            ("iPadnCustomIcon60x60@3x.png", 180),
            ("iPadnCustomIcon76x76@2x~ipad.png", 152),
            ("iPadnCustomIcon83.5x83.5@2x~ipad.png", 167),
        ]
        var outputs: [(String, Data)] = []
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        for (filename, pixels) in specs {
            guard let ctx = CGContext(
                data: nil,
                width: pixels,
                height: pixels,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw RepackageError.invalidIcon
            }
            ctx.interpolationQuality = .high
            ctx.draw(square, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
            guard let scaled = ctx.makeImage(),
                  let mutableData = CFDataCreateMutable(nil, 0),
                  let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
                throw RepackageError.invalidIcon
            }
            CGImageDestinationAddImage(dest, scaled, nil)
            guard CGImageDestinationFinalize(dest) else {
                throw RepackageError.invalidIcon
            }
            outputs.append((filename, mutableData as Data))
        }
        return outputs
    }

    private static func isMainInfoPlist(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
    }

    private static func isExtensionPath(_ relative: String) -> Bool {
        relative == "PlugIns" || relative.hasPrefix("PlugIns/")
            || relative == "Extensions" || relative.hasPrefix("Extensions/")
    }

    private static func isWatchOrClipPath(_ relative: String) -> Bool {
        relative == "Watch" || relative.hasPrefix("Watch/")
            || relative == "AppClips" || relative.hasPrefix("AppClips/")
    }

    private static func isLocalizedInfoPlistStrings(path: String, appPrefix: String) -> Bool {
        guard path.hasPrefix(appPrefix) else { return false }
        let rel = String(path.dropFirst(appPrefix.count))
        let parts = rel.split(separator: "/")
        return parts.count == 2 && parts[0].hasSuffix(".lproj") && parts[1] == "InfoPlist.strings"
    }

    private static func shouldOmitEntry(path: String, appPrefix: String, options: Options) -> Bool {
        let base = (path as NSString).lastPathComponent
        if path.hasPrefix("__MACOSX/") && base.hasPrefix("._") { return true }
        guard path.hasPrefix(appPrefix) else { return false }
        let rel = String(path.dropFirst(appPrefix.count))
        if options.removeExtensions && isExtensionPath(rel) { return true }
        if options.removeWatchOrClip && isWatchOrClipPath(rel) { return true }
        return false
    }

    private static func rewriteLocalizedDisplayName(entry: Entry, from archive: Archive, newName: String) throws -> Data? {
        let data = try extractSmall(entry, from: archive, limit: 1024 * 1024)
        var format: PropertyListSerialization.PropertyListFormat = .binary
        guard var dict = try PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any] else {
            return nil
        }
        guard dict["CFBundleDisplayName"] != nil || dict["CFBundleName"] != nil else { return nil }
        if dict["CFBundleDisplayName"] != nil { dict["CFBundleDisplayName"] = newName }
        if dict["CFBundleName"] != nil { dict["CFBundleName"] = newName }
        let targetFormat: PropertyListSerialization.PropertyListFormat = (format == .openStep) ? .binary : format
        return try PropertyListSerialization.data(fromPropertyList: dict, format: targetFormat, options: 0)
    }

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

    private static func extractSmall(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        guard entry.type == .file, entry.uncompressedSize <= UInt64(limit) else {
            throw RepackageError.unsafeArchive("oversized \(entry.path)")
        }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry, bufferSize: 16 * 1024) { chunk in
            guard data.count + chunk.count <= limit else {
                throw RepackageError.unsafeArchive("oversized \(entry.path)")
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
            throw RepackageError.unsafeArchive(entry.path)
        }
        guard entry.uncompressedSize <= maxSingleEntryBytes else {
            throw RepackageError.unsafeArchive("oversized \(entry.path)")
        }
        var totalSoFar = cumulativeBytes
        if entry.uncompressedSize <= UInt64(maxInMemoryEntryBytes) {
            var data = Data()
            data.reserveCapacity(Int(entry.uncompressedSize))
            _ = try source.extract(entry, bufferSize: 64 * 1024) { chunk in
                guard data.count + chunk.count <= maxInMemoryEntryBytes else {
                    throw RepackageError.unsafeArchive("oversized \(entry.path)")
                }
                let next = totalSoFar.addingReportingOverflow(UInt64(chunk.count))
                guard !next.overflow, next.partialValue <= maxCumulativeBytes else {
                    throw RepackageError.unsafeArchive("oversized archive")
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
                .appendingPathComponent("repack-copy-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            guard FileManager.default.createFile(atPath: scratch.path, contents: nil) else {
                throw RepackageError.writeFailed(AppText.text("无法创建临时文件"))
            }
            let handle = try FileHandle(forWritingTo: scratch)
            var entryBytes: UInt64 = 0
            do {
                _ = try source.extract(entry, bufferSize: 256 * 1024) { chunk in
                    let nextEntry = entryBytes.addingReportingOverflow(UInt64(chunk.count))
                    let nextTotal = totalSoFar.addingReportingOverflow(UInt64(chunk.count))
                    guard !nextEntry.overflow, nextEntry.partialValue <= maxSingleEntryBytes,
                          !nextTotal.overflow, nextTotal.partialValue <= maxCumulativeBytes else {
                        throw RepackageError.unsafeArchive("oversized \(entry.path)")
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
}
