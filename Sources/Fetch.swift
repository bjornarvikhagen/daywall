// Network data: weather (wttr.in for location, MET Norway for conditions), market quotes
// (Yahoo Finance and Fondpuls) and the aurora forecast (NOAA). Everything is cached in the data folder.

import Foundation

// MARK: - HTTP, cache and JSON helpers

final class DataBox: @unchecked Sendable { var data: Data? }

/// Blocking GET. nil unless the server answers 200.
func httpGet(_ url: URL, userAgent: String = "Mozilla/5.0") -> Data? {
    var req = URLRequest(url: url, timeoutInterval: 12)
    req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    let box = DataBox(), sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { d, r, _ in
        if (r as? HTTPURLResponse)?.statusCode == 200 { box.data = d }
        sem.signal()
    }.resume()
    sem.wait()
    return box.data
}

func modified(_ file: URL) -> Date? { (try? fm.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date }

/// A copy younger than `maxAge` from the data folder, else a fresh download, else the old copy.
/// `valid` rejects downloads (and cached copies) that can't be used.
func cached(_ name: String, maxAge: TimeInterval, valid: (Data) -> Bool = { _ in true },
            download: () -> Data?) -> Data? {
    let file = appDir.appendingPathComponent(name)
    let old = (try? Data(contentsOf: file)).flatMap { valid($0) ? $0 : nil }
    if let old, let mod = modified(file), Date().timeIntervalSince(mod) < maxAge { return old }
    if let new = download(), valid(new) {
        try? new.write(to: file)
        return new
    }
    if old != nil { log("\(name): download failed, using the cached copy") }
    return old
}

func json(_ data: Data?) -> Any? { data.flatMap { try? JSONSerialization.jsonObject(with: $0) } }

/// Walks nested JSON, e.g. `dig(root, "chart", "result", 0, "meta")`.
func dig(_ value: Any?, _ path: Any...) -> Any? {
    path.reduce(value) { cur, key in
        if let k = key as? String { return (cur as? [String: Any])?[k] }
        guard let i = key as? Int, let a = cur as? [Any], a.indices.contains(i) else { return nil }
        return a[i]
    }
}

// MARK: - Weather

struct Weather {
    var tempC: Int?
    var feelsC: Int?
    var desc = ""
    var category = "clear"  // clear | partly | cloudy | rain | snow | fog | storm
    var area = ""
    var lat = 59.91, lon = 10.75  // Oslo until we know better
}

/// wttr.in turns DAYWALL_LOCATION (or your IP) into coordinates and a place name; MET Norway
/// (api.met.no, the data behind yr.no) gives the conditions. wttr's own conditions are the fallback.
func fetchWeather() -> Weather? {
    let loc = location.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
    let data = cached("weather.json", maxAge: 1800, valid: { json($0) != nil }) {
        URL(string: "https://wttr.in/\(loc)?format=j1").flatMap { try? Data(contentsOf: $0) }
    }
    guard let root = json(data) else { return nil }

    var w = Weather()
    if let cur = dig(root, "current_condition", 0) {
        w.tempC = (dig(cur, "temp_C") as? String).flatMap { Int($0) }
        w.feelsC = (dig(cur, "FeelsLikeC") as? String).flatMap { Int($0) }
        w.category = wttrCategory((dig(cur, "weatherCode") as? String).flatMap { Int($0) } ?? 113)
        w.desc = (dig(cur, "weatherDesc", 0, "value") as? String ?? "").trimmingCharacters(in: .whitespaces)
    }
    // The region ("Oslo") rather than wttr's nearest named place, which can be an obscure spot nearby
    // ("Kongshamn", "Vika") even when the coordinates are right.
    let region = (dig(root, "nearest_area", 0, "region", 0, "value") as? String ?? "").trimmingCharacters(in: .whitespaces)
    w.area = region.isEmpty ? dig(root, "nearest_area", 0, "areaName", 0, "value") as? String ?? "" : region
    if let la = (dig(root, "nearest_area", 0, "latitude") as? String).flatMap({ Double($0) }),
       let lo = (dig(root, "nearest_area", 0, "longitude") as? String).flatMap({ Double($0) }) {
        w.lat = la; w.lon = lo
    }
    if let met = fetchMET(lat: w.lat, lon: w.lon) {
        w.tempC = met.temp; w.feelsC = met.feels; w.desc = met.desc; w.category = met.category
    }
    return w
}

/// Current conditions from MET Norway's locationforecast.
private func fetchMET(lat: Double, lon: Double) -> (temp: Int, feels: Int, desc: String, category: String)? {
    let la = (lat * 10000).rounded() / 10000, lo = (lon * 10000).rounded() / 10000  // MET wants ≤ 4 decimals
    let data = cached("met.json", maxAge: 1800, valid: { d in
        guard let c = dig(json(d), "geometry", "coordinates") as? [Double], c.count >= 2 else { return false }
        return abs(c[0] - lo) < 0.01 && abs(c[1] - la) < 0.01
    }) {
        URL(string: "https://api.met.no/weatherapi/locationforecast/2.0/compact?lat=\(la)&lon=\(lo)")
            .flatMap { httpGet($0, userAgent: "daywall/1.0 github.com/bjornarvikhagen/daywall") }
    }
    guard let series = dig(json(data), "properties", "timeseries") as? [[String: Any]] else {
        log("no MET data, using wttr.in conditions")
        return nil
    }

    // Latest entry at or before the moment being drawn (normally the first one, for the current hour).
    let iso = ISO8601DateFormatter()
    let entry = series.last { (iso.date(from: $0["time"] as? String ?? "") ?? .distantFuture) <= now } ?? series.first
    guard let t = dig(entry, "data", "instant", "details", "air_temperature") as? Double else { return nil }
    let symbol = (dig(entry, "data", "next_1_hours", "summary", "symbol_code") as? String)
        ?? (dig(entry, "data", "next_6_hours", "summary", "symbol_code") as? String) ?? "cloudy"

    // Wind chill (Environment Canada / JAG-TI), valid at ≤ 10 °C and > 4.8 km/h.
    let windKmh = (dig(entry, "data", "instant", "details", "wind_speed") as? Double ?? 0) * 3.6
    var feels = t
    if t <= 10 && windKmh > 4.8 {
        let v = pow(windKmh, 0.16)
        feels = 13.12 + 0.6215 * t - 11.37 * v + 0.3965 * t * v
    }
    let base = symbol.replacingOccurrences(of: "_day", with: "").replacingOccurrences(of: "_night", with: "")
        .replacingOccurrences(of: "_polartwilight", with: "")
    return (Int(t.rounded()), Int(feels.rounded()), metDescription(base), metCategory(base))
}

private func metCategory(_ s: String) -> String {
    if s.contains("thunder") { return "storm" }
    if s.contains("snow") || s.contains("sleet") { return "snow" }
    if s.contains("rain") { return "rain" }
    switch s {
    case "clearsky", "fair": return "clear"
    case "partlycloudy": return "partly"
    case "fog": return "fog"
    default: return "cloudy"
    }
}

private let metNorwegian: [String: String] = [
    "clearsky": "Klarvær", "fair": "Lettskyet", "partlycloudy": "Delvis skyet", "cloudy": "Skyet", "fog": "Tåke",
    "rain": "Regn", "lightrain": "Lett regn", "heavyrain": "Kraftig regn",
    "rainshowers": "Regnbyger", "lightrainshowers": "Lette regnbyger", "heavyrainshowers": "Kraftige regnbyger",
    "sleet": "Sludd", "lightsleet": "Lett sludd", "heavysleet": "Kraftig sludd",
    "sleetshowers": "Sluddbyger", "lightsleetshowers": "Lette sluddbyger", "heavysleetshowers": "Kraftige sluddbyger",
    "snow": "Snø", "lightsnow": "Lett snø", "heavysnow": "Kraftig snø",
    "snowshowers": "Snøbyger", "lightsnowshowers": "Lette snøbyger", "heavysnowshowers": "Kraftige snøbyger",
]

/// "lightrainshowersandthunder" → "Light rain showers and thunder" (or the Norwegian name).
private func metDescription(_ s: String) -> String {
    if nb {
        let thunder = s.hasSuffix("andthunder")
        let core = thunder ? String(s.dropLast("andthunder".count)) : s
        if let n = metNorwegian[core] { return thunder ? n + " og torden" : n }
    }
    let fixed = ["clearsky": "Clear sky", "fair": "Fair", "partlycloudy": "Partly cloudy", "cloudy": "Cloudy", "fog": "Fog"]
    if let f = fixed[s] { return f }
    let d = s.replacingOccurrences(of: "andthunder", with: " and thunder")
        .replacingOccurrences(of: "showers", with: " showers")
        .replacingOccurrences(of: "light", with: "light ")
        .replacingOccurrences(of: "heavy", with: "heavy ")
        .replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
    return capFirst(d)
}

/// wttr.in / WorldWeatherOnline condition codes, only used when MET is unavailable.
private func wttrCategory(_ code: Int) -> String {
    switch code {
    case 113: return "clear"
    case 116: return "partly"
    case 119, 122: return "cloudy"
    case 143, 248, 260: return "fog"
    case 200, 386, 389, 392, 395: return "storm"
    case 179, 182, 185, 227, 230, 317, 320, 323, 326, 329, 332, 335, 338, 350, 362, 365, 368, 371, 374, 377:
        return "snow"
    default: return "rain"
    }
}

/// Streak/flake density for the weather texture.
func precipitationIntensity(_ desc: String) -> CGFloat {
    let d = desc.lowercased()
    if d.contains("heavy") || d.contains("kraftig") { return 1.6 }
    if d.contains("light") || d.contains("lett") { return 0.6 }
    return 1
}

// MARK: - Market quotes (Yahoo Finance chart API, cached 10 min)

struct Quote: Codable {
    let label: String
    let symbol: String
    let price: Double
    let prev: Double?
    let currency: String
    var estimated: Bool? = nil
    /// About 30 daily closes, oldest first, for the sparkline.
    var history: [Double]? = nil

    var priceText: String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        f.maximumFractionDigits = estimated != true && price >= 1000 ? 0 : 2
        f.minimumFractionDigits = estimated != true && price >= 1000 ? 0 : 2
        let n = f.string(from: NSNumber(value: price)) ?? "\(price)"
        if estimated == true { return n + " kr" }
        return (currency == "USD" && !symbol.hasPrefix("^")) ? "$" + n : n
    }

    var changeText: String {
        guard let prev else { return "—" }
        let change = prev > 0 ? (price / prev - 1) * 100 : 0
        return (change >= 0 ? "+" : "−") + String(format: "%.1f%%", abs(change))
    }
}

/// Each symbol falls back to its cached quote on its own if its download fails.
func fetchQuotes() -> [Quote] {
    let file = appDir.appendingPathComponent("quotes.json")
    let old = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Quote].self, from: $0) } ?? []
    if let mod = modified(file), Date().timeIntervalSince(mod) < 600, old.elementsEqual(tickers, by: { $0.symbol == $1.symbol && $0.label == $1.label }) {
        return old
    }
    let quotes = tickers.compactMap { t -> Quote? in
        let enc = t.symbol.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-."))) ?? t.symbol
        let meta = dig(json(URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/\(enc)?range=1d&interval=1d")
            .flatMap { httpGet($0) }), "chart", "result", 0, "meta")
        if let price = dig(meta, "regularMarketPrice") as? Double {
            return Quote(label: t.label, symbol: t.symbol, price: price,
                         prev: dig(meta, "chartPreviousClose") as? Double ?? price, currency: dig(meta, "currency") as? String ?? "")
        }
        log("quote fetch failed for \(t.symbol), using cached")
        guard let saved = old.first(where: { $0.symbol == t.symbol }) else { return nil }
        return Quote(label: t.label, symbol: t.symbol, price: saved.price, prev: saved.prev, currency: saved.currency)
    }
    if let d = try? JSONEncoder().encode(quotes) { try? d.write(to: file) }
    return quotes
}

// MARK: - Fondpuls fund estimates (cached 5 min per fund)

private struct FundEstimate {
    let price: Double
    let previousClose: Double?
    let updatedAt: Date?
}

private func fundEstimate(_ data: Data?) -> FundEstimate? {
    let chart = json(data)
    guard let points = dig(chart, "points") as? [[String: Any]],
          let latest = points.last(where: { ($0["close"] as? Double ?? 0) > 0 }),
          let price = latest["close"] as? Double else { return nil }

    var previousClose = dig(chart, "previousClose") as? Double
    if (previousClose ?? 0) <= 0 {
        // Fondpuls reports estimatedChange as a fraction when no previous close is available.
        previousClose = (latest["estimatedChange"] as? Double).flatMap { $0 > -1 ? price / (1 + $0) : nil }
    }

    let timestamp = (latest["date"] as? String ?? "")
        .replacingOccurrences(of: " ", with: "T")
        .replacingOccurrences(of: #"\+00$"#, with: "Z", options: .regularExpression)
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let fractional = iso.date(from: timestamp)
    iso.formatOptions = [.withInternetDateTime]
    return FundEstimate(price: price, previousClose: previousClose, updatedAt: fractional ?? iso.date(from: timestamp))
}

func fetchFundQuotes() -> [Quote] {
    let slugCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
    return funds.compactMap { fund in
        let slug = fund.symbol
        guard slug.unicodeScalars.allSatisfy(slugCharacters.contains),
              let url = URL(string: "https://fondpuls.no/api/funds/\(slug)/chart?range=1d") else {
            log("invalid Fondpuls slug: \(slug)")
            return nil
        }
        let data = cached("fondpuls-\(slug).json", maxAge: 300, valid: { fundEstimate($0) != nil }) {
            let first = httpGet(url)
            guard let estimate = fundEstimate(first) else { return nil }
            if let updated = estimate.updatedAt, Date().timeIntervalSince(updated) < 300 { return first }

            // A stale chart triggers a background refresh. Give Fondpuls time to finish before retrying.
            Thread.sleep(forTimeInterval: 0.75)
            let second = httpGet(url)
            if let updated = fundEstimate(second)?.updatedAt, updated >= (estimate.updatedAt ?? .distantPast) {
                return second
            }
            return first
        }
        guard let estimate = fundEstimate(data) else {
            log("no Fondpuls estimate for \(slug)")
            return nil
        }
        return Quote(label: fund.label, symbol: slug, price: estimate.price,
                     prev: estimate.previousClose, currency: "NOK", estimated: true)
    }
}

// MARK: - Price history for the sparklines (cached 6 h per instrument)

/// Roughly the last month of daily closes: Yahoo's chart for tickers, Fondpuls' 1-month chart for funds.
func withHistory(_ quotes: [Quote]) -> [Quote] {
    quotes.map { q in
        var q = q
        let closes: [Double]
        if q.estimated == true {
            guard let url = URL(string: "https://fondpuls.no/api/funds/\(q.symbol)/chart?range=1mo") else { return q }
            let data = cached("history-fondpuls-\(q.symbol).json", maxAge: 6 * 3600,
                              valid: { dig(json($0), "points") is [Any] }) { httpGet(url) }
            closes = (dig(json(data), "points") as? [[String: Any]] ?? []).compactMap { $0["close"] as? Double }
        } else {
            let enc = q.symbol.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-."))) ?? q.symbol
            guard let url = URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/\(enc)?range=1mo&interval=1d") else { return q }
            let safe = q.symbol.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
            let data = cached("history-\(safe).json", maxAge: 6 * 3600,
                              valid: { dig(json($0), "chart", "result", 0, "indicators") != nil }) { httpGet(url) }
            closes = (dig(json(data), "chart", "result", 0, "indicators", "quote", 0, "close") as? [Any] ?? [])
                .compactMap { $0 as? Double }
        }
        let valid = closes.filter { $0 > 0 }
        q.history = valid.count >= 2 ? valid : nil
        return q
    }
}

// MARK: - Aurora (NOAA SWPC planetary Kp forecast, cached 1 h)

/// Highest forecast Kp from 3 hours ago to 12 hours ahead.
func fetchKp() -> Double? {
    let data = cached("kp.json", maxAge: 3600) {
        URL(string: "https://services.swpc.noaa.gov/products/noaa-planetary-k-index-forecast.json").flatMap { httpGet($0) }
    }
    guard let rows = json(data) as? [[String: Any]] else { return nil }
    let f = formatter("yyyy-MM-dd'T'HH:mm:ss", utc: true)
    let from = now.addingTimeInterval(-3 * 3600), to = now.addingTimeInterval(12 * 3600)
    return rows.compactMap { r -> Double? in
        guard let t = f.date(from: r["time_tag"] as? String ?? ""), t >= from, t <= to else { return nil }
        return (r["kp"] as? NSNumber)?.doubleValue
    }.max()
}

/// 0 = nothing, 1 = possible, 2 = likely. The Kp needed depends on latitude (Oslo ≈ Kp 4 for "possible").
func auroraLevel(kp: Double?, lat: Double) -> Int {
    guard let kp, abs(lat) >= 45 else { return 0 }
    let needed = max(1, (67 - abs(lat)) / 1.75)
    return kp >= needed + 1 ? 2 : kp >= needed ? 1 : 0
}
