import WidgetKit
import SwiftUI
import Security

// MARK: - Glucose shared by the watch app

/// Mirrors the type of the same name in `WatchApp Extension/ExtensionDelegate.swift`.
struct WidgetGlucosePayload: Codable {
    let value: Double
    let unit: String
    let date: Date
    let trend: String?
}

/// Reads the keychain item the watch app writes on every new glucose reading.
enum WidgetGlucoseKeychain {
    static let service = "com.loopkit.Loop.WatchWidgetGlucose"
    static let account = "latest"

    static var accessGroup: String? {
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String, !prefix.isEmpty else {
            return nil
        }
        return prefix + "com.loopkit.LoopWatchShared"
    }

    static func read() -> WidgetGlucosePayload? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(WidgetGlucosePayload.self, from: data)
    }
}

// MARK: - Timeline

struct GlucoseEntry: TimelineEntry {
    /// When this entry starts showing.
    let date: Date
    let glucose: String
    let trend: String
    /// When the reading was taken; nil when there is none. Views render its age live.
    let glucoseDate: Date?
    let isStale: Bool

    static var placeholder: GlucoseEntry {
        GlucoseEntry(date: Date(), glucose: "120", trend: "→", glucoseDate: Date(), isStale: false)
    }
}

struct GlucoseTimelineProvider: TimelineProvider {
    /// A reading older than this is shown dimmed with its value replaced by dashes.
    let stalenessInterval: TimeInterval = 15 * 60

    func placeholder(in context: Context) -> GlucoseEntry { .placeholder }

    func getSnapshot(in context: Context, completion: @escaping (GlucoseEntry) -> Void) {
        if context.isPreview {
            completion(.placeholder)
            return
        }
        completion(entries(at: Date()).first ?? .placeholder)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlucoseEntry>) -> Void) {
        // The watch app reloads this timeline on every new reading. The policy date is only a
        // safety net, kept long so it doesn't eat the reload budget those readings need.
        completion(Timeline(entries: entries(at: Date()), policy: .after(Date().addingTimeInterval(30 * 60))))
    }

    /// The current reading, followed by the moment it turns stale.
    private func entries(at now: Date) -> [GlucoseEntry] {
        guard let payload = WidgetGlucoseKeychain.read(), payload.value > 0 else {
            return [GlucoseEntry(date: now, glucose: "---", trend: "", glucoseDate: nil, isStale: true)]
        }

        let staleEntry = GlucoseEntry(date: max(now, payload.date.addingTimeInterval(stalenessInterval)),
                                      glucose: "---", trend: "", glucoseDate: payload.date, isStale: true)
        if now.timeIntervalSince(payload.date) > stalenessInterval {
            return [staleEntry]
        }

        let glucose: String
        if payload.unit.hasPrefix("mmol") {
            glucose = String(format: "%.1f", payload.value)
        } else {
            glucose = String(format: "%.0f", payload.value)
        }
        return [
            GlucoseEntry(date: now, glucose: glucose, trend: payload.trend ?? "", glucoseDate: payload.date, isStale: false),
            staleEntry,
        ]
    }
}

// MARK: - Views

/// The reading's age, counted by the system so it stays true between timeline reloads.
struct AgeText: View {
    let glucoseDate: Date?

    var body: some View {
        if let glucoseDate {
            Text(glucoseDate, style: .relative)
        } else {
            Text("no data")
        }
    }
}

struct CircularView: View {
    let entry: GlucoseEntry
    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Text(entry.glucose + entry.trend)
                    .font(.system(size: entry.glucose.count > 3 ? 13 : 15, weight: .bold, design: .rounded))
                    .foregroundColor(entry.isStale ? .gray : .white)
                    .minimumScaleFactor(0.7)
                AgeText(glucoseDate: entry.glucoseDate)
                    .font(.system(size: 9, design: .rounded))
                    .foregroundColor(entry.isStale ? .red : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 4)
            }
        }
    }
}

struct CornerView: View {
    let entry: GlucoseEntry
    var body: some View {
        Text(entry.glucose + entry.trend)
            .font(.system(size: 16, weight: .bold, design: .rounded))
            .foregroundColor(entry.isStale ? .gray : .white)
            // Bend the reading along the bezel like the label, so the corner doesn't clip it.
            .widgetCurvesContent()
            .widgetLabel {
                AgeText(glucoseDate: entry.glucoseDate)
            }
    }
}

struct RectangularView: View {
    let entry: GlucoseEntry
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.glucose + entry.trend)
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(entry.isStale ? .gray : .white)
                HStack(spacing: 3) {
                    AgeText(glucoseDate: entry.glucoseDate)
                    if entry.glucoseDate != nil {
                        Text("ago")
                    }
                }
                .font(.system(size: 11))
                .foregroundColor(entry.isStale ? .red : .secondary)
            }
            Spacer()
        }
    }
}

struct InlineView: View {
    let entry: GlucoseEntry
    var body: some View {
        if let glucoseDate = entry.glucoseDate {
            Text("\(entry.glucose)\(entry.trend) · \(glucoseDate, style: .relative)")
        } else {
            Text("\(entry.glucose) · no data")
        }
    }
}

@main
struct GlucoseWidget: Widget {
    let kind = "GlucoseWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GlucoseTimelineProvider()) { entry in
            GlucoseWidgetView(entry: entry)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Glucose")
        .description("Live glucose from Loop")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct GlucoseWidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: GlucoseEntry
    var body: some View {
        switch family {
        case .accessoryCircular: CircularView(entry: entry)
        case .accessoryCorner: CornerView(entry: entry)
        case .accessoryRectangular: RectangularView(entry: entry)
        case .accessoryInline: InlineView(entry: entry)
        @unknown default: CircularView(entry: entry)
        }
    }
}
