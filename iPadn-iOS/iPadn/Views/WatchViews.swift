import SwiftUI
import Charts

extension WatchChange {
    /// A short tag for lists.
    var tag: LocalizedStringKey {
        switch self {
        case .newVersion: return "新版本"
        case .priceDrop: return "降价"
        case .free: return "限免"
        case .priceRise: return "涨价"
        case .delisted: return "已下架"
        case .relisted: return "重新上架"
        }
    }
    var tint: Color {
        switch self {
        case .free, .priceDrop: return .green
        case .newVersion, .relisted: return UX.tint
        case .priceRise: return .secondary
        case .delisted: return .orange
        }
    }
}

/// A followed app in the list: current price and version, and the latest change.
struct WatchRow: View {
    @EnvironmentObject private var store: ToolStore
    let app: StoreApp
    var body: some View {
        let record = store.watchRecord(app.id)
        let price = record.flatMap { record in record.price.map { WatchService.format($0, currency: record.currency) } }
        let version = (record?.version).flatMap { $0.isEmpty ? nil : $0 } ?? (app.version.isEmpty ? nil : app.version)
        let subtitle = [price, version.map { "v" + $0 }].compactMap { $0 }.joined(separator: " · ")
        AppRow(app: app, subtitle: subtitle.isEmpty ? nil : subtitle, badge: badge(record))
    }
    private func badge(_ record: WatchRecord?) -> (text: LocalizedStringKey, tint: Color)? {
        guard let record else { return nil }
        if record.delisted { return app.isDelisted ? nil : (WatchChange.delisted.tag, WatchChange.delisted.tint) }
        return record.recentChange().map { ($0.tag, $0.tint) }
    }
}

/// Price changes recorded since the app was followed.
struct PriceHistorySection: View {
    @EnvironmentObject private var store: ToolStore
    let app: StoreApp
    @State private var country: String?
    /// The account's storefront, then the comparison storefronts with a record.
    private var countries: [String] {
        var list = [store.watchCountry]
        for code in store.settings.priceRegions.map({ $0.uppercased() })
        where !list.contains(code) && store.watch[WatchRecord.key(id: app.id, country: code)]?.price != nil {
            list.append(code)
        }
        return list
    }
    var body: some View {
        let shown = country.flatMap { countries.contains($0) ? $0 : nil } ?? store.watchCountry
        if countries.count > 1 {
            LabeledContent("地区") {
                Picker("地区", selection: Binding(get: { shown }, set: { UX.feedback(); country = $0 })) {
                    ForEach(countries, id: \.self) { Text(StoreRegions.flag($0) + " " + StoreRegions.name($0)).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden()
            }
        }
        if let record = store.watch[WatchRecord.key(id: app.id, country: shown)] {
            if record.delisted {
                Text("当前地区已下架，获取过的账号仍可下载。").font(UX.Fonts.value).foregroundStyle(UX.Palette.secondaryText)
            }
            if let price = record.price {
                LabeledContent("当前价格") {
                    Text(verbatim: WatchService.format(price, currency: record.currency))
                        .monospacedDigit()
                }
            }
            if store.settings.targetPrices, let price = record.price, price > 0 {
                TargetPriceRow(record: record) { store.setWatchTarget($0, id: app.id, country: shown) }
            }
            if record.history.count > 1 {
                if let low = record.history.map(\.price).min() {
                    LabeledContent("关注以来最低") {
                        Text(verbatim: WatchService.format(low, currency: record.currency))
                            .monospacedDigit()
                    }
                }
                PriceHistoryChart(record: record)
                    .cardRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 20))
            } else {
                Text("从 \(record.started.formatted(date: .abbreviated, time: .omitted)) 开始记录，价格有变化后会在这里显示走势。")
                    .font(UX.Fonts.note.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText)
            }
        } else if store.watchChecking {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在读取价格…").foregroundStyle(UX.Palette.secondaryText)
            }
        } else {
            InlineIssue(message: AppText.text("暂时无法读取价格，请稍后重试。")) {
                UX.tapLight()
                Task { await store.checkWatched(force: true) }
            }
        }
    }
}

/// The price a drop has to reach before iPadn announces it; empty means any drop.
private struct TargetPriceRow: View {
    @EnvironmentObject private var store: ToolStore
    let record: WatchRecord
    let save: (Double?) -> Void
    @State private var text = ""
    @State private var invalidHint: String?
    @FocusState private var focused: Bool

    private var currencySymbol: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = record.currency
        formatter.locale = AppText.locale
        return formatter.currencySymbol ?? record.currency
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("目标价")
                Spacer()
                Text(verbatim: currencySymbol)
                    .font(UX.Fonts.value.monospacedDigit())
                    .foregroundStyle(UX.Palette.secondaryText)
                TextField("不限（任意降价）", text: $text)
                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    .focused($focused).frame(maxWidth: 132)
                    .accessibilityIdentifier("watch.target-price")
                if !text.isEmpty {
                    Button {
                        UX.tapSoft()
                        text = ""
                        invalidHint = nil
                        if !focused {
                            save(nil)
                            store.infoMessage = AppText.text("已清除目标价提醒")
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(UX.Fonts.value)
                            .foregroundStyle(UX.Palette.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除目标价")
                }
            }
            if let invalidHint {
                Text(verbatim: invalidHint)
                    .font(UX.Fonts.capsule)
                    .foregroundStyle(UX.Semantic.warningText)
            }
            Text(record.target == nil ? "不填则每次降价提醒；设价后降至目标价或限免时提醒。"
                 : "降到 \(WatchService.format(record.target ?? 0, currency: record.currency)) 或以下时提醒；限免仍会提醒。")
                .font(UX.Fonts.note.monospacedDigit()).foregroundStyle(UX.Palette.secondaryText)
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focused {
                    Spacer()
                    Button("完成") {
                        UX.feedback()
                        focused = false
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear { text = Self.string(record.target) }
        .compatibleOnChange(of: record.key) { _ in text = Self.string(record.target); invalidHint = nil }
        .compatibleOnChange(of: focused) { editing in
            guard !editing else { invalidHint = nil; return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if record.target != nil {
                    save(nil)
                    UX.feedback()
                    store.infoMessage = AppText.text("已清除目标价提醒")
                }
                text = ""
                invalidHint = nil
                return
            }
            if let value = Self.value(trimmed) {
                if record.target != value {
                    save(value)
                    UX.feedback()
                    store.infoMessage = AppText.text("已设置目标价")
                }
                text = Self.string(value)
                invalidHint = nil
            } else {
                UX.warning()
                invalidHint = AppText.text("请输入大于 0 的有效价格")
                text = Self.string(record.target)
            }
        }
    }
    /// Accepts either decimal separator, whatever the keyboard offers.
    static func value(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "٫", with: ".")
        guard let value = Double(cleaned), value > 0, value.isFinite, value <= 1_000_000_000 else { return nil }
        return value
    }
    static func string(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        if let exact = Int(exactly: value) { return String(exact) }
        return String(format: "%.2f", value)
    }
}

struct PriceHistoryChart: View {
    let record: WatchRecord
    var body: some View {
        // Prices hold until the next change: draw steps, extended to today.
        let points = record.history + (record.history.last.map { [PricePoint(date: max(Date(), $0.date), price: $0.price)] } ?? [])
        let peak = points.map(\.price).max() ?? 0
        Chart {
            ForEach(Array(points.enumerated()), id: \.offset) { item in
                AreaMark(x: .value(AppText.text("日期"), item.element.date), y: .value(AppText.text("价格"), item.element.price))
                    .interpolationMethod(.stepEnd)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [UX.tint.opacity(0.08), UX.tint.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                LineMark(x: .value(AppText.text("日期"), item.element.date), y: .value(AppText.text("价格"), item.element.price))
                    .interpolationMethod(.stepEnd)
                    .foregroundStyle(UX.tint)
            }
            ForEach(Array(record.history.enumerated()), id: \.offset) { item in
                PointMark(x: .value(AppText.text("日期"), item.element.date), y: .value(AppText.text("价格"), item.element.price))
                    .symbolSize(28)
                    .foregroundStyle(UX.tint)
            }
        }
        .chartYScale(domain: 0...(peak > 0 ? peak * 1.12 : 10))
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel {
                    if let price = value.as(Double.self) {
                        Text(WatchService.format(price, currency: record.currency))
                            .monospacedDigit()
                    }
                }
            }
        }
        .frame(height: 160)
        .accessibilityLabel("价格走势")
    }
}
