import AppIntents
import Foundation

extension OpalDestination: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Opal screen"
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .home: "Home", .search: "Search", .library: "Library",
        .downloads: "Downloads", .player: "Player",
    ]
}

struct OpenOpalScreen: AppIntent {
    static var title: LocalizedStringResource = "Open Opal screen"
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Screen", default: .home)
    var destination: OpalDestination

    @MainActor func perform() async throws -> some IntentResult {
        opal_ios_shortcut(destination.action)
        return .result()
    }
}

struct ResumeOpalPlayback: AppIntent {
    static var title: LocalizedStringResource = "Resume Opal playback"
    static var openAppWhenRun: Bool = true

    @MainActor func perform() async throws -> some IntentResult {
        opal_ios_shortcut(6)
        return .result()
    }
}

struct PauseOpalPlayback: AppIntent {
    static var title: LocalizedStringResource = "Pause Opal playback"
    static var openAppWhenRun: Bool = true

    @MainActor func perform() async throws -> some IntentResult {
        opal_ios_shortcut(7)
        return .result()
    }
}

struct OpalShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenOpalScreen(), phrases: [
            "Open \(\.$destination) in \(.applicationName)",
            "Show \(\.$destination) in \(.applicationName)"
        ], shortTitle: "Open Opal screen", systemImageName: "rectangle.grid.2x2")
        AppShortcut(intent: ResumeOpalPlayback(), phrases: [
            "Resume playback in \(.applicationName)"
        ], shortTitle: "Resume playback", systemImageName: "play.fill")
        AppShortcut(intent: PauseOpalPlayback(), phrases: [
            "Pause playback in \(.applicationName)"
        ], shortTitle: "Pause playback", systemImageName: "pause.fill")
    }
}

@_cdecl("opal_ios_widget_url")
public func opalWidgetURL(_ raw: UnsafePointer<CChar>?) -> Bool {
    guard let raw, let url = String(validatingUTF8: raw), let destination = OpalDestination(link: url) else { return false }
    opal_ios_shortcut(destination.action)
    return true
}

@_cdecl("opal_ios_activity")
public func opalActivity(_ title: UnsafePointer<CChar>?, _ playing: Bool, _ elapsed: Double, _ duration: Double) {
    #if OPAL_WIDGETS
    let playback = OpalPlayback(title: title.flatMap { String(validatingUTF8: $0) },
                                playing: playing, elapsed: elapsed, duration: duration)
    Task { @MainActor in OpalPublisher.shared.publish(playback) }
    #endif
}
