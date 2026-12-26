import ActivityKit
import SwiftUI
import WidgetKit

@main
struct OpalWidgets: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        PlaybackLiveActivity()
    }
}

private struct Entry: TimelineEntry {
    let date: Date
    var media: OpalPlayback?
}

private struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date()) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let entry = current()
        var entries = [entry]
        if let media = entry.media { entries.append(Entry(date: media.expiry)) }
        completion(Timeline(entries: entries, policy: .never))
    }

    private func current() -> Entry {
        let now = Date()
        guard let data = OpalPlayback.sharedDefaults()?.data(forKey: OpalPlayback.storageKey),
              let media = try? JSONDecoder().decode(OpalPlayback.self, from: data), media.expiry > now
        else { return Entry(date: now) }
        return Entry(date: now, media: media)
    }
}

private struct PlaybackSummary: View {
    let media: OpalPlayback?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Opal", systemImage: media.map { $0.playing ? "waveform" : "pause.fill" } ?? "diamond.fill")
                .font(.caption.bold()).foregroundStyle(.cyan)
            Text(media?.title ?? "Open Opal").font(.headline).lineLimit(2).privacySensitive()
            if let media, let interval = media.playbackInterval {
                if media.playing {
                    ProgressView(timerInterval: interval, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .tint(.cyan)
                } else {
                    ProgressView(value: media.position, total: media.duration).tint(.cyan)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HomeWidgetBody: View {
    @Environment(\.widgetFamily) private var family
    let media: OpalPlayback?
    var body: some View {
        HStack {
            PlaybackSummary(media: media)
            if family == .systemMedium {
                VStack(alignment: .leading, spacing: 14) {
                    Link(destination: OpalDestination.search.url) { Label("Search", systemImage: "magnifyingglass") }
                    Link(destination: OpalDestination.library.url) { Label("Library", systemImage: "books.vertical") }
                    Link(destination: OpalDestination.downloads.url) { Label("Downloads", systemImage: "arrow.down.circle") }
                }.font(.subheadline.weight(.medium))
            }
        }
        .foregroundStyle(.white)
        .widgetURL(media == nil ? OpalDestination.home.url : OpalDestination.player.url)
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(red: 0.07, green: 0.19, blue: 0.32), Color(red: 0.06, green: 0.06, blue: 0.11)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

private struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: OpalPlayback.widgetKind, provider: Provider()) { entry in
            HomeWidgetBody(media: entry.media)
        }
        .configurationDisplayName("Opal")
        .description("Return to playback, find media, or open your downloads.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct PlaybackLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            PlaybackSummary(media: context.isStale ? nil : context.state)
                .padding().activityBackgroundTint(.black).foregroundStyle(.white)
                .widgetURL(OpalDestination.player.url)
        } dynamicIsland: { context in
            let media = context.isStale ? nil : context.state
            let symbol = media?.playing == true ? "waveform" : "pause.fill"
            return DynamicIsland {
                DynamicIslandExpandedRegion(.center) { PlaybackSummary(media: media) }
            } compactLeading: {
                Image(systemName: "diamond.fill").foregroundStyle(.cyan)
            } compactTrailing: {
                Image(systemName: symbol)
            } minimal: {
                Image(systemName: symbol).foregroundStyle(.cyan)
            }.widgetURL(OpalDestination.player.url).keylineTint(.cyan)
        }
    }
}
