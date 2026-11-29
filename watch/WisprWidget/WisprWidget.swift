// Watch-face complication: a mic button that opens the WisprWatch remote.
import SwiftUI
import WidgetKit

struct MicEntry: TimelineEntry { let date: Date }

struct MicProvider: TimelineProvider {
    func placeholder(in context: Context) -> MicEntry { MicEntry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (MicEntry) -> Void) { completion(MicEntry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<MicEntry>) -> Void) {
        completion(Timeline(entries: [MicEntry(date: .now)], policy: .never))   // never changes
    }
}

private let wisprYellow = Color(red: 1.0, green: 0.776, blue: 0.161)

struct MicComplication: View {
    @Environment(\.widgetFamily) private var family
    var entry: MicEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    Image(systemName: "mic.fill").font(.system(size: 22, weight: .bold))
                        .foregroundStyle(wisprYellow).widgetAccentable()
                }
            case .accessoryCorner:
                Image(systemName: "mic.fill").font(.system(size: 20, weight: .bold))
                    .foregroundStyle(wisprYellow).widgetAccentable()
                    .widgetLabel("Wispr")
            case .accessoryInline:
                Label("Wispr", systemImage: "mic.fill")
            default:   // rectangular
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill").font(.system(size: 22, weight: .bold))
                        .foregroundStyle(wisprYellow).widgetAccentable()
                    VStack(alignment: .leading) {
                        Text("WisprWatch").font(.headline)
                        Text("Tap to open").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .containerBackground(for: .widget) { Color.clear }
    }
}

@main
struct WisprWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WisprMic", provider: MicProvider()) { MicComplication(entry: $0) }
            .configurationDisplayName("WisprWatch")
            .description("Opens the Wispr remote.")
            .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}
