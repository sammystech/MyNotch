import SwiftUI
import EventKit

final class CalendarController: ObservableObject {
    private let store = EKEventStore()
    @Published var events: [EKEvent] = []
    @Published var status: String = "Loading…"
    @Published var denied = false
    private var observers: [NSObjectProtocol] = []

    init() {
        // The app runs for days: reload when events change (another device,
        // the Calendar app) and when the day rolls over. It used to load once
        // at launch and then show launch day's agenda forever.
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in self?.reloadIfAllowed() },
            nc.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in self?.reloadIfAllowed() },
        ]
    }

    func reloadIfAllowed() {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return }
        load()
    }

    /// The Calendar tab came up: this is when macOS may ask for access.
    func open() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:    load()
        case .notDetermined: requestAndLoad()
        default:             denied = true; status = "Calendar access is off"
        }
    }

    func requestAndLoad() {
        store.requestFullAccessToEvents { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.denied = !granted
                if granted { self.load() }
                else { self.status = "Calendar access is off" }
            }
        }
    }

    func load() {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        // events(matching:) is a blocking SQLite + XPC query into calendaraccessd
        // — routinely 200-800ms with CalDAV/Exchange accounts, which visibly
        // stalled the panel when run on the main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // startDate/endDate are implicitly-unwrapped optionals in EventKit
            // and CAN be nil for synced/detached recurrence instances — sorting
            // or formatting those crashes. Drop them defensively.
            let found = self.store.events(matching: predicate)
                .filter { $0.startDate != nil && $0.endDate != nil }
                .sorted { $0.startDate < $1.startDate }
            DispatchQueue.main.async {
                self.events = found
                self.status = found.isEmpty ? "No events today" : ""
                self.denied = false
            }
        }
    }
}

// The day and the weather on one line, then what's left of today.
struct CalendarPanel: View {
    @ObservedObject var controller: CalendarController
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var state = NotchState.shared
    @State private var showWeather = Prefs.shared.weather && Prefs.shared.weatherAltLayout

    var body: some View {
        if showWeather && prefs.weather {
            WeatherPage { withAnimation(NotchMotion.tab) { showWeather = false } }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                header
                if state.extended { weekStrip(Date()) }
                agenda
            }
        }
    }

    private var header: some View {
        let now = Date()
        return HStack(alignment: .center) {
            Text("\(now.formatted(.dateTime.weekday(.wide))) \(now.formatted(.dateTime.day()))")
                .font(.islandHero)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if prefs.weather {
                Button { withAnimation(NotchMotion.tab) { showWeather = true } } label: { WeatherInline() }
                    .buttonStyle(PressStyle(scale: 0.95))
                    .onAppear { Weather.shared.sync() }
                    .help("Show weather")
                    .accessibilityHint("Shows the forecast")
            }
        }
        .frame(height: 28)
    }

    /// Pulled down ("Show more"): the week around today.
    private func weekStrip(_ today: Date) -> some View {
        let cal = Calendar.current
        let start = cal.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let days = (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
        return HStack(spacing: 0) {
            ForEach(days, id: \.self) { d in
                let isToday = cal.isDate(d, inSameDayAs: today)
                VStack(spacing: 5) {
                    Text(d.formatted(.dateTime.weekday(.narrow)))
                        .font(.islandCaption)
                        .foregroundColor(.ink2)
                    Text(d.formatted(.dateTime.day()))
                        .font(.islandLabel.monospacedDigit())
                        .foregroundColor(isToday ? .inkInverse : .ink)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(isToday ? Color.ink : .clear))
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement()
                .accessibilityLabel(d.formatted(date: .complete, time: .omitted) + (isToday ? ", today" : ""))
            }
        }
    }

    @ViewBuilder private var agenda: some View {
        if controller.denied {
            EmptyState(symbol: "calendar.badge.exclamationmark", title: "Calendar access is off") {
                PillButton(title: "Open Settings") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                        NSWorkspace.shared.open(u)
                    }
                }
            }
        } else if controller.events.isEmpty {
            EmptyState(symbol: "calendar", title: controller.status)
        } else {
            ScrollViewReader { scroll in
                ScrollView(showsIndicators: false) {
                    // Every minute, so "Now", Join and the faded past keep up.
                    TimelineView(.everyMinute) { _ in
                        VStack(spacing: 12) {
                            // id: \.self (EKEvent is a class, so this is identity).
                            // eventIdentifier can be nil AND duplicates across
                            // same-day recurrences, which made SwiftUI drop rows.
                            ForEach(controller.events, id: \.self) { ev in
                                EventRow(event: ev).id(ev)
                            }
                        }
                        .padding(.bottom, 16)
                    }
                }
                .fadesOut()
                // Start at what's on now or next, not at this morning.
                .onAppear { scrollToNext(scroll) }
                .onChange(of: controller.events) { _, _ in scrollToNext(scroll) }
            }
        }
    }
}

extension CalendarPanel {
    private func scrollToNext(_ scroll: ScrollViewProxy) {
        guard !state.extended,        // pulled down there's room for the whole day
              let next = controller.events.first(where: { !$0.isAllDay && ($0.endDate as Date?).map { $0 > Date() } ?? false })
        else { return }
        scroll.scrollTo(next, anchor: .top)
    }
}

/// Finds the video-call link in an event: its URL, then location, then notes.
enum MeetingLink {
    private static let hosts = ["zoom.us", "zoomgov.com", "meet.google.com", "teams.microsoft.com", "teams.live.com",
                                "webex.com", "facetime.apple.com", "whereby.com", "meet.jit.si"]

    static func find(url: URL?, location: String?, notes: String?) -> URL? {
        if let url, isCall(url) { return url }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for text in [location, notes].compactMap({ $0 }) {
            let all = NSRange(text.startIndex..., in: text)
            for m in detector?.matches(in: text, range: all) ?? [] {
                if let u = m.url, isCall(u) { return u }
            }
        }
        return nil
    }

    /// Exact host or a subdomain of it, over https — not merely "contains".
    private static func isCall(_ u: URL) -> Bool {
        guard u.scheme == "https", let h = u.host?.lowercased(), u.path.count > 1 else { return false }
        return hosts.contains { h == $0 || h.hasSuffix("." + $0) }
    }
}

private struct EventRow: View {
    let event: EKEvent

    /// Click: show it in Calendar.
    private func openInCalendar() {
        let id = event.calendarItemIdentifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        if let u = URL(string: "ical://ekevent/\(id)?method=show&options=more") { NSWorkspace.shared.open(u) }
    }

    var body: some View {
        let now = Date()
        let start = event.startDate as Date?, end = event.endDate as Date?
        let isNow = !event.isAllDay && (start.map { $0 <= now } ?? false) && (end.map { $0 > now } ?? false)
        let isPast = !event.isAllDay && (end.map { $0 <= now } ?? false)
        // `calendar` is another EventKit IUO that can be nil.
        let color = Color(event.calendar?.cgColor ?? CGColor(gray: 0.6, alpha: 1))
        // Join shows from 15 minutes before the start until the end.
        let soon = !event.isAllDay && !isPast && (start.map { $0.timeIntervalSince(now) < 15 * 60 } ?? false)
        let call = soon ? MeetingLink.find(url: event.url, location: event.location, notes: event.notes) : nil

        return HStack(spacing: 12) {
            Capsule().fill(color).frame(width: 4)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title ?? "(no title)")
                    .font(.islandTitle)
                    .lineLimit(1)
                Text(detail(now, isNow: isNow))
                    .font(.islandBody.monospacedDigit())
                    .foregroundColor(.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let call {
                PillButton(title: "Join", prominent: true) { NSWorkspace.shared.open(call) }
                    .accessibilityLabel("Join \(event.title ?? "call")")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .opacity(isPast ? 0.5 : 1)
        .contentShape(Rectangle())
        .onTapGesture { Haptics.confirm(); openInCalendar() }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Show in Calendar") { openInCalendar() }
        .help("Show in Calendar")
    }

    /// "Now, until 10:30", "In 12 min, until 11:00", "12:30 – 1:30", "All day".
    private func detail(_ now: Date, isNow: Bool) -> String {
        if event.isAllDay { return "All day" }
        guard let start = event.startDate as Date?, let end = event.endDate as Date? else { return "" }
        let f = Date.FormatStyle.dateTime.hour().minute()
        if isNow { return "Now, until \(end.formatted(f))" }
        let mins = Int((start.timeIntervalSince(now) / 60).rounded(.up))
        if mins > 0 && mins < 60 { return "In \(mins) min, until \(end.formatted(f))" }
        return "\(start.formatted(f)) – \(end.formatted(f))"
    }
}
