import SwiftUI

struct PackageLibraryRow: View {
    let name: String
    let icon: URL?
    let metadata: String
    let status: String
    var symbol: String? = nil
    var color: Color = .secondary
    var iconSize: CGFloat = 54
    var trailingNote: String? = nil
    var badge: String? = nil
    var badgeTint: Color = UX.tint
    var platform: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        AppIcon(url: icon, size: min(iconSize, 44)).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: name)
                                    .font(UX.Fonts.bodyMedium)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let badge, !badge.isEmpty {
                                    TagBadge(text: LocalizedStringKey(badge), tint: badgeTint, flexibleWidth: true)
                                }
                            }
                            if let trailingNote, !trailingNote.isEmpty {
                                Text(verbatim: trailingNote)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    rowDetails
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    AppIcon(url: icon, size: iconSize).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: name)
                                .font(UX.Fonts.bodyMedium)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            if let badge, !badge.isEmpty {
                                TagBadge(text: LocalizedStringKey(badge), tint: badgeTint, flexibleWidth: true)
                                    .layoutPriority(1)
                            }
                            if let trailingNote, !trailingNote.isEmpty {
                                Spacer(minLength: 4)
                                Text(verbatim: trailingNote)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(UX.Palette.secondaryText)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        rowDetails
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var rowDetails: some View {
        if platform != nil || !metadata.isEmpty {
            HStack(spacing: 5) {
                if let platform, !platform.isEmpty {
                    PlatformGlyph(platform: platform, size: 14)
                        .frame(minWidth: 15)
                }
                if !metadata.isEmpty {
                    Text(verbatim: metadata)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(UX.Palette.secondaryText)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            Text(verbatim: status)
                .foregroundStyle(color)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(UX.Fonts.note)
    }
}

enum PackageStage {
    static func displayName(_ name: String) -> String {
        if name.count > 37, UUID(uuidString: String(name.prefix(36))) != nil,
           name[name.index(name.startIndex, offsetBy: 36)] == "-" {
            return String(name.dropFirst(37))
        }
        return name
    }

}

/// The decrypted product card above 概览 in PackageInfo, reading
/// the live record.
struct DecryptProductRow: View {
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject private var ui = FairPlayPresentation.shared
    @ObservedObject private var records = DecryptRecordStore.shared
    let record: DecryptRecord

    var body: some View {
        let live = records.records.first { $0.id == record.id } ?? record
        let style = DecryptOutcomeStyle(live)
        let job = ui.job(for: live, manager: manager)
        let source = ui.source(for: live, job: job, manager: manager)
        let cleanName = PackageStage.displayName(job?.app.name ?? live.appName)
        let rawVersion = (live.version ?? job?.app.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel = rawVersion.isEmpty ? "" : AppVersionLabel.of(rawVersion)
        let sizeText = live.outputBytes.map { Int64($0).byteLabel } ?? ""
        let metadata = [versionLabel, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        let platform: String? = {
            if let label = job?.platformLabel, label == "tvOS" || label == "iPad" { return label }
            return nil
        }()
        PackageLibraryRow(
            name: AppShortName.of(cleanName),
            icon: ui.iconURL(for: live, job: job, source: source, manager: manager),
            metadata: metadata,
            status: style.title,
            symbol: style.symbol,
            color: style.color,
            platform: platform
        )
    }
}
