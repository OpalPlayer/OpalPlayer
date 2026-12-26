import ActivityKit
import UIKit
import WidgetKit

// Called by the existing player state publisher, with no timer or decoder
// of its own. Coalesce updates while ActivityKit is processing an older one.
@MainActor
final class OpalPublisher {
    static let shared = OpalPublisher()
    private var latest: OpalPlayback?
    private var dirty = false
    private var busy = false
    private var first = true
    private var requested = false
    private let defaults = OpalPlayback.sharedDefaults()

    func publish(_ next: OpalPlayback?) {
        let changed = first || (next?.requiresUpdate(after: latest) ?? (latest != nil))
        guard changed || (next?.playing == true && !requested && UIApplication.shared.applicationState == .active) else { return }
        first = false
        if next == nil { requested = false }
        latest = next
        if changed, let defaults {
            if let next, let data = try? JSONEncoder().encode(next) {
                defaults.set(data, forKey: OpalPlayback.storageKey)
            } else {
                defaults.removeObject(forKey: OpalPlayback.storageKey)
            }
            WidgetCenter.shared.reloadTimelines(ofKind: OpalPlayback.widgetKind)
        }
        dirty = true
        guard !busy else { return }
        busy = true
        Task {
            while dirty {
                dirty = false
                await updateActivity(latest)
            }
            busy = false
        }
    }

    private func updateActivity(_ current: OpalPlayback?) async {
        let active = Activity<NowPlayingAttributes>.activities
        guard let current else {
            for activity in active { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        let content = ActivityContent(state: current, staleDate: current.expiry)
        if let activity = active.first {
            requested = true
            await activity.update(content)
            return
        }
        // Don't recreate a dismissed activity on every playback observation.
        guard !requested, current.playing, UIApplication.shared.applicationState == .active else { return }
        requested = true
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        _ = try? Activity.request(attributes: NowPlayingAttributes(), content: content, pushType: nil)
    }
}
