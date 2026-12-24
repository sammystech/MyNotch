import SwiftUI
import AppKit
import CoreLocation

// MARK: - Weather at a glance
//
// Open-Meteo (free, no key). Location: a city the user typed wins; else
// CoreLocation (when-in-use); else a "Set location" state. Fetches run off
// the main thread, the last result is cached in UserDefaults, and it
// refreshes every 20 minutes while the feature is on. Requests carry only
// coordinates / a city name and a generic User-Agent.

struct WeatherHour: Codable, Hashable {
    var time: Date
    var temp: Double
    var code: Int
    var isDay: Bool
}

struct WeatherSnapshot: Codable {
    var temp: Double
    var code: Int
    var isDay: Bool
    var high: Double
    var low: Double
    var hours: [WeatherHour]
    var place: String
    var fetched: Date
}

final class Weather: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = Weather()

    @Published private(set) var snapshot: WeatherSnapshot?
    @Published private(set) var needsLocation = false
    @Published private(set) var loading = false

    private let refreshEvery: TimeInterval = 20 * 60
    private var timer: Timer?
    private var manager: CLLocationManager?
    private var started = false
    private let d = UserDefaults.standard

    static let userAgent = "MyNotch-Weather/1.0"
    static var fahrenheit: Bool { Locale.current.measurementSystem == .us }

    private override init() {
        super.init()
        if let data = d.data(forKey: "weatherCache"),
           let s = try? JSONDecoder().decode(WeatherSnapshot.self, from: data) { snapshot = s }
    }

    /// Manually chosen place (lat, lon, name), or nil to use CoreLocation.
    private var manual: (Double, Double, String)? {
        guard let name = d.string(forKey: "weatherCity"), d.object(forKey: "weatherLat") != nil else { return nil }
        return (d.double(forKey: "weatherLat"), d.double(forKey: "weatherLon"), name)
    }

    /// Called when the weather is about to be shown and on pref changes.
    func sync() {
        guard Prefs.shared.weather else { timer?.invalidate(); timer = nil; started = false; return }
        if !started {
            started = true
            timer = Timer.scheduledTimer(withTimeInterval: refreshEvery, repeats: true) { [weak self] _ in
                self?.refresh(force: true)
            }
        }
        refresh(force: false)
    }

    func refresh(force: Bool) {
        guard Prefs.shared.weather else { return }
        if !force, let s = snapshot, Date().timeIntervalSince(s.fetched) < refreshEvery { return }
        if let m = manual { fetch(lat: m.0, lon: m.1, place: m.2); return }
        locate(ask: false)
    }

    // MARK: Location

    /// `ask`: the user pressed something (setup, "Use My Location"), so macOS
    /// may show its question. It only appears over an active app; asking from
    /// the background got no answer, ever, and left the weather blank.
    func locate(ask: Bool = true) {
        let m = manager ?? {
            let m = CLLocationManager()
            m.delegate = self
            m.desiredAccuracy = kCLLocationAccuracyKilometer
            manager = m
            return m
        }()
        switch m.authorizationStatus {
        case .notDetermined:
            needsLocation = snapshot == nil
            guard ask else { return }
            NSApp.activate(ignoringOtherApps: true)
            m.requestWhenInUseAuthorization()   // answer arrives in the delegate
        case .denied, .restricted: locationDenied()
        default: m.requestLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        switch m.authorizationStatus {
        case .notDetermined: break
        case .denied, .restricted: if manual == nil { locationDenied() }
        default: if manual == nil { m.requestLocation() }
        }
    }

    /// No permission and no typed city: drop any cached reading (it was for
    /// a place we can no longer confirm) and ask for a city instead.
    private func locationDenied() {
        snapshot = nil
        needsLocation = true
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manual == nil, let c = locations.last?.coordinate else { return }
        // Round to ~1 km: plenty for weather, and less precise data leaves the Mac.
        let lat = (c.latitude * 100).rounded() / 100, lon = (c.longitude * 100).rounded() / 100
        CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: lat, longitude: lon)) { [weak self] marks, _ in
            self?.fetch(lat: lat, lon: lon, place: marks?.first?.locality ?? "")
        }
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        if snapshot == nil && manual == nil { needsLocation = true }
    }

    /// Ask for a city. The notch panel can't take keyboard focus, so this
    /// uses a small alert of our own (the app is activated just for it).
    func promptForCity() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Weather Location"
        alert.informativeText = "Type a city. Leave empty to use this Mac's location."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "City"
        field.stringValue = d.string(forKey: "weatherCity") ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let city = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if city.isEmpty {
            ["weatherCity", "weatherLat", "weatherLon"].forEach { d.removeObject(forKey: $0) }
            needsLocation = false
            locate()
        } else {
            setCity(city)
        }
    }

    func setCity(_ name: String) {
        Self.geocode(name) { [weak self] hit in
            guard let self else { return }
            guard let (lat, lon, place) = hit else {
                self.needsLocation = self.snapshot == nil
                let alert = NSAlert()
                alert.messageText = "Couldn't find \u{201C}\(name)\u{201D}"
                alert.informativeText = "Check the spelling and your internet connection."
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
                return
            }
            self.d.set(place, forKey: "weatherCity")
            self.d.set(lat, forKey: "weatherLat")
            self.d.set(lon, forKey: "weatherLon")
            self.needsLocation = false
            self.fetch(lat: lat, lon: lon, place: place)
        }
    }

    // MARK: Network

    private func fetch(lat: Double, lon: Double, place: String) {
        DispatchQueue.main.async { self.loading = true }
        Self.forecast(lat: lat, lon: lon, place: place) { [weak self] snap in
            guard let self else { return }
            self.loading = false
            guard let snap else { return }       // keep the cached one on failure
            self.snapshot = snap
            self.needsLocation = false
            if let data = try? JSONEncoder().encode(snap) { self.d.set(data, forKey: "weatherCache") }
        }
    }

    private static func get(_ url: URL, _ done: @escaping (Data?) -> Void) {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            done(ok ? data : nil)
        }.resume()
    }

    /// Completion on the main queue.
    static func forecast(lat: Double, lon: Double, place: String, _ done: @escaping (WeatherSnapshot?) -> Void) {
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            .init(name: "latitude", value: String(lat)),
            .init(name: "longitude", value: String(lon)),
            .init(name: "current", value: "temperature_2m,weather_code,is_day"),
            .init(name: "hourly", value: "temperature_2m,weather_code,is_day"),
            .init(name: "daily", value: "temperature_2m_max,temperature_2m_min"),
            .init(name: "timezone", value: "auto"),
            .init(name: "forecast_days", value: "2"),
            .init(name: "timeformat", value: "unixtime"),
            .init(name: "temperature_unit", value: fahrenheit ? "fahrenheit" : "celsius"),
        ]
        get(c.url!) { data in
            let snap = data.flatMap { parse($0, place: place) }
            DispatchQueue.main.async { done(snap) }
        }
    }

    static func parse(_ data: Data, place: String) -> WeatherSnapshot? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cur = j["current"] as? [String: Any],
              let temp = (cur["temperature_2m"] as? NSNumber)?.doubleValue,
              let code = (cur["weather_code"] as? NSNumber)?.intValue,
              let daily = j["daily"] as? [String: Any],
              let hi = (daily["temperature_2m_max"] as? [NSNumber])?.first?.doubleValue,
              let lo = (daily["temperature_2m_min"] as? [NSNumber])?.first?.doubleValue,
              let hourly = j["hourly"] as? [String: Any],
              let times = hourly["time"] as? [NSNumber],
              let temps = hourly["temperature_2m"] as? [NSNumber],
              let codes = hourly["weather_code"] as? [NSNumber]
        else { return nil }
        let days = hourly["is_day"] as? [NSNumber] ?? []
        let now = Date()
        var hours: [WeatherHour] = []
        for i in 0..<min(times.count, temps.count, codes.count) {
            let t = Date(timeIntervalSince1970: times[i].doubleValue)
            guard t > now else { continue }           // next whole hours only
            hours.append(WeatherHour(time: t, temp: temps[i].doubleValue, code: codes[i].intValue,
                                     isDay: i < days.count ? days[i].intValue == 1 : true))
            if hours.count == 6 { break }
        }
        return WeatherSnapshot(temp: temp, code: code, isDay: (cur["is_day"] as? NSNumber)?.intValue != 0,
                               high: hi, low: lo, hours: hours, place: place, fetched: now)
    }

    /// Completion on the main queue: (lat, lon, display name) or nil.
    static func geocode(_ name: String, _ done: @escaping ((Double, Double, String)?) -> Void) {
        var c = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        c.queryItems = [.init(name: "name", value: name), .init(name: "count", value: "1"),
                        .init(name: "language", value: "en"), .init(name: "format", value: "json")]
        get(c.url!) { data in
            var hit: (Double, Double, String)?
            if let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let r = (j["results"] as? [[String: Any]])?.first,
               let lat = (r["latitude"] as? NSNumber)?.doubleValue,
               let lon = (r["longitude"] as? NSNumber)?.doubleValue {
                hit = (lat, lon, r["name"] as? String ?? name)
            }
            DispatchQueue.main.async { done(hit) }
        }
    }

    // MARK: WMO weather codes

    static func symbol(_ code: Int, day: Bool) -> String {
        switch code {
        case 0:         return day ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2:      return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3:         return "cloud.fill"
        case 45, 48:    return "cloud.fog.fill"
        case 51...57:   return "cloud.drizzle.fill"
        case 61...67, 80...82: return code == 65 || code == 82 ? "cloud.heavyrain.fill" : "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99:   return "cloud.bolt.rain.fill"
        default:        return "cloud.fill"
        }
    }

    static func condition(_ code: Int) -> String {
        switch code {
        case 0: return "Clear"
        case 1: return "Mostly Clear"
        case 2: return "Partly Cloudy"
        case 3: return "Cloudy"
        case 45, 48: return "Fog"
        case 51...57: return "Drizzle"
        case 61...67: return "Rain"
        case 71...77: return "Snow"
        case 80...82: return "Showers"
        case 85, 86: return "Snow Showers"
        case 95...99: return "Thunderstorms"
        default: return "—"
        }
    }

    static func deg(_ t: Double) -> String { "\(Int(t.rounded()))°" }
}

// MARK: - Views

/// The Calendar header's weather: symbol and temperature.
struct WeatherInline: View {
    @ObservedObject private var weather = Weather.shared

    var body: some View {
        HStack(spacing: 6) {
            if let s = weather.snapshot {
                Image(systemName: Weather.symbol(s.code, day: s.isDay))
                    .symbolRenderingMode(.multicolor)
                    .font(.system(size: 15))
                Text(Weather.deg(s.temp)).font(.islandTitle.monospacedDigit())
            } else if weather.needsLocation {
                Image(systemName: "location.fill").font(.system(size: 11))
                Text("Set location").font(.islandLabel)
            }
        }
        .foregroundColor(.ink)
        .frame(height: 28)
        .contentShape(Rectangle())
    }
}

/// The forecast (a click on the weather, or "Big Weather Page" in Settings).
struct WeatherPage: View {
    @ObservedObject private var weather = Weather.shared
    var onClose: () -> Void

    var body: some View {
        Group {
            if let s = weather.snapshot {
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        Image(systemName: Weather.symbol(s.code, day: s.isDay))
                            .symbolRenderingMode(.multicolor)
                            .font(.system(size: 34))
                            .frame(width: 46)
                            .accessibilityHidden(true)
                        Text(Weather.deg(s.temp))
                            .font(.system(size: 44, weight: .regular).monospacedDigit())
                        VStack(alignment: .leading, spacing: 1) {
                            Button(action: { weather.promptForCity() }) {
                                Text(s.place.isEmpty ? "Here" : s.place).font(.islandTitle).lineLimit(1)
                            }
                            .buttonStyle(PressStyle(scale: 0.96))
                            .help("Change location")
                            Text("\(Weather.condition(s.code)), \(Weather.deg(s.high)) / \(Weather.deg(s.low))")
                                .font(.islandBody.monospacedDigit())
                                .foregroundColor(.ink2)
                                .lineLimit(1)
                                .accessibilityLabel("\(Weather.condition(s.code)), high \(Weather.deg(s.high)), low \(Weather.deg(s.low))")
                        }
                        Spacer(minLength: 24)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 0) {
                        ForEach(s.hours.prefix(6), id: \.self) { h in
                            VStack(spacing: 6) {
                                Text(h.time.formatted(.dateTime.hour()))
                                    .font(.islandCaption)
                                    .foregroundColor(.ink2)
                                Image(systemName: Weather.symbol(h.code, day: h.isDay))
                                    .symbolRenderingMode(.multicolor)
                                    .font(.system(size: 17))
                                    .frame(height: 20)
                                Text(Weather.deg(h.temp)).font(.islandLabel.monospacedDigit())
                            }
                            .frame(maxWidth: .infinity)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: 170)
                .frame(maxHeight: .infinity, alignment: .top)
            } else if weather.needsLocation {
                EmptyState(symbol: "location.slash", title: "Where are you?") {
                    HStack(spacing: 8) {
                        PillButton(title: "Use My Location", prominent: true) { weather.locate() }
                        PillButton(title: "Type a City") { weather.promptForCity() }
                    }
                }
            } else {
                EmptyState(symbol: "cloud.sun", title: "Loading weather\u{2026}")
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.ink2)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.fill))
            }
            .buttonStyle(PressStyle())
            .help("Back to today")
            .accessibilityLabel("Back to today")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { weather.sync() }
    }
}
