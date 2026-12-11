import Foundation

/// Which chart the home page shows (item 103): grossing, free or paid,
/// switched by the segmented bar in the chart header. Always the
/// signed-in account's storefront, this device's platform and all
/// categories, top 100.
enum ChartKind: String, CaseIterable {
    case grossing, free, paid
}

/// The home charts, from Apple's public RSS feeds.
enum ChartService {
    /// The feed's name for a chart kind and platform; Apple TV has no
    /// chart feed.
    static func feed(_ kind: ChartKind, _ platform: AppPlatform) -> String? {
        switch (kind, platform) {
        case (.grossing, .iOS): return "topgrossingapplications"
        case (.grossing, .iPadOS): return "topgrossingipadapplications"
        case (.grossing, .macOS): return "topgrossingmacapps"
        case (.free, .iOS): return "topfreeapplications"
        case (.free, .iPadOS): return "topfreeipadapplications"
        case (.free, .macOS): return "topfreemacapps"
        case (.paid, .iOS): return "toppaidapplications"
        case (.paid, .iPadOS): return "toppaidipadapplications"
        case (.paid, .macOS): return "toppaidmacapps"
        case (_, .tvOS): return nil
        }
    }

    /// The ranked App IDs of the chart, best first (at most 100).
    static func ids(kind: ChartKind, platform: AppPlatform, country: String) async throws -> [String] {
        guard let feed = feed(kind, platform) else { return [] }
        guard let url = URL(string: "https://itunes.apple.com/\(country.lowercased())/rss/\(feed)/limit=100/json") else { return [] }
        let (data, _) = try await HTTPClient.shared.request(url, headers: ["Accept": "application/json"])
        return parse(data)
    }

    /// Entry IDs in order; one entry arrives as an object, none as no key.
    static func parse(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = json["feed"] as? [String: Any] else { return [] }
        let entries: [[String: Any]]
        if let list = feed["entry"] as? [[String: Any]] { entries = list }
        else if let one = feed["entry"] as? [String: Any] { entries = [one] }
        else { entries = [] }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let id = ((entry["id"] as? [String: Any])?["attributes"] as? [String: Any])?["im:id"] as? String,
                  UInt64(id) != nil, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    /// The chart's apps with their full store listing, in chart order.
    static func apps(kind: ChartKind, platform: AppPlatform, country: String) async throws -> [StoreApp] {
        let ids = try await ids(kind: kind, platform: platform, country: country)
        guard !ids.isEmpty else { return [] }
        let found = try await StoreService.lookup(ids: ids, country: country).apps
        return ids.compactMap { found[$0] }
    }
}
