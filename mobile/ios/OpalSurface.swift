import Foundation

// Public deep links are navigation-only. In particular they cannot control
// playback, run a search, or hand an arbitrary URL to the player's file loader.
enum OpalDestination: String, CaseIterable, Sendable {
    case home, search, library, downloads, player

    var action: Int32 {
        switch self {
        case .home: return 1
        case .search: return 2
        case .library: return 3
        case .downloads: return 4
        case .player: return 5
        }
    }

    var url: URL { URL(string: "opal://open/" + rawValue)! }

    init?(link: String) {
        guard let route = Self.allCases.first(where: { $0.url.absoluteString == link }) else { return nil }
        self = route
    }
}

#if OPAL_WIDGETS
// The extension receives only this presentation state. Never share the
// media URL, credentials, library database or file bookmarks.
struct OpalPlayback: Codable, Hashable, Sendable {
    static let widgetKind = "OpalNowPlaying"
    static let storageKey = "OpalPlayback.v1"
    let title: String
    let playing: Bool
    let position: Double
    let duration: Double
    let observed: Date

    init?(title: String?, playing: Bool, elapsed: Double, duration: Double, now: Date = Date()) {
        guard let text = title?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let rawLink = text.contains("://") || text.hasPrefix("/") ||
            text.lowercased().hasPrefix("magnet:") || text.lowercased().hasPrefix("data:")
        self.title = rawLink ? "Opal" : String(text.prefix(100))
        self.playing = playing
        self.duration = duration.isFinite && duration > 0 ? min(duration, 31_536_000) : 0
        self.position = elapsed.isFinite && self.duration > 0 ? min(max(elapsed, 0), self.duration) : 0
        observed = now
    }

    var playbackInterval: ClosedRange<Date>? {
        guard duration > 0 else { return nil }
        let start = observed.addingTimeInterval(-position)
        return start...start.addingTimeInterval(duration)
    }

    var expiry: Date {
        let limit = observed.addingTimeInterval(playing ? 8 * 3600 : 1800)
        if playing, let end = playbackInterval?.upperBound { return min(end, limit) }
        return limit
    }

    // Native timer views advance without app callbacks. Ignore normal clock
    // movement and minor decoder jitter, but propagate seeks and state changes.
    func requiresUpdate(after prior: Self?) -> Bool {
        guard let prior, title == prior.title, playing == prior.playing,
              abs(duration - prior.duration) < 1, observed < prior.expiry else { return true }
        guard duration > 0 else { return false }
        let predicted = prior.position + (playing ? observed.timeIntervalSince(prior.observed) : 0)
        return abs(position - predicted) >= 4
    }

    static func sharedDefaults() -> UserDefaults? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "OpalAppGroup") as? String,
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil else { return nil }
        return UserDefaults(suiteName: group)
    }
}
#endif
