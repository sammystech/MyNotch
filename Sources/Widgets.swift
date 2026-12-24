import Foundation

// The widget registry. To add a new widget:
//   1. Add a case here with a title + SF Symbol.
//   2. Add a matching branch in NotchRootView's `switch state.selected`.
//   3. (Optional) create a controller + panel view for it.
enum WidgetKind: String, CaseIterable, Identifiable {
    /// Tabs shown around the notch. Settings is reached by its own gear button.
    static var tabs: [WidgetKind] { allCases.filter { $0 != .settings } }

    /// Switched on in Settings. The gear can't be switched off.
    var isOn: Bool {
        let p = Prefs.shared
        switch self {
        case .mirror:   return p.mirrorTab
        case .music:    return p.musicTab
        case .shelf:    return p.shelfTab
        case .calendar: return p.calendarTab
        case .settings: return true
        }
    }
    /// Where to land when the wanted tab is off. Never the Mirror by itself.
    static var firstOn: WidgetKind { tabs.first { $0.isOn && $0 != .mirror } ?? .settings }

    case mirror
    case music
    case shelf
    case calendar
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .calendar: return "Calendar"
        case .mirror:   return "Mirror"
        case .music:    return "Music"
        case .shelf:    return "Tray"
        case .settings: return "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .calendar: return "calendar"
        case .mirror:   return "camera"
        case .music:    return "music.note"
        case .shelf:    return "tray.full"
        case .settings: return "gearshape.fill"
        }
    }

    /// Filled variant for the selected tab, the way Apple tab bars do it.
    var activeSymbol: String {
        switch self {
        case .calendar: return "calendar"
        case .mirror:   return "camera.fill"
        case .music:    return "music.note"
        case .shelf:    return "tray.full.fill"
        case .settings: return "gearshape.fill"
        }
    }
}
