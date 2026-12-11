import Foundation

/// The grossing chart, from Apple's public RSS feeds. It is the only
/// chart the home page shows (item 87): the other charts and the
/// region/genre pickers were removed, so the feed is always the
/// grossing chart for the signed-in account's storefront, all categories.
enum ChartService {
    /// The feed's name for a platform; Apple TV has no chart feed.
    static func feed(_ platform: AppPlatform) -> String? {
        switch platform {
        case .iOS: return "topgrossingapplications"
        case .iPadOS: return "topgrossingipadapplications"
        case .macOS: return "topgrossingmacapps"
        case .tvOS: return nil
        }
    }

    /// The ranked App IDs of the grossing chart, best first (at most 100).
    static func ids(platform: AppPlatform, country: String) async throws -> [String] {
        guard let feed = feed(platform) else { return [] }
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
    static func apps(platform: AppPlatform, country: String) async throws -> [StoreApp] {
        let ids = try await ids(platform: platform, country: country)
        guard !ids.isEmpty else { return [] }
        let found = try await StoreService.lookup(ids: ids, country: country).apps
        return ids.compactMap { found[$0] }
    }
}
