// The wallpaper layout: five hairlines, four columns, and everything written in them.
//
//   A: year + month grid      B: week + hero (date, daylight, moon, …)
//   C: colour of the day      D: weather, month, week agenda
//      + markets at the bottom
//
// The fifth hairline doubles as a 24 h axis: midnight at the top, daylight in coral, now as a dot.

import CoreGraphics
import CoreText
import Foundation

/// Everything one wallpaper shows, worked out once in main.swift.
struct Scene {
    let palette: Palette
    let weather: Weather?
    let quotes: [Quote]
    let agenda: Agenda?
    let hero: String
    let fxKind: String
    let fxIntensity: CGFloat
    let auroraNote: String?
}

/// Same layout all day (seeded by the date), drifting slowly with the time of day.
private var layoutSeed: UInt64 {
    let comps = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
    return UInt64(comps.year! * 10000 + comps.month! * 100 + comps.day!) &* 2654435761
}
private var dayDrift: CGFloat { CGFloat(now.timeIntervalSince(Calendar.current.startOfDay(for: now)) / 86400) }

private func context(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
}

/// The wallpaper as one image.
func render(_ scene: Scene, w: Int, h: Int) -> CGImage {
    let bg = renderBackground(scene.palette, w: w, h: h, seed: layoutSeed, drift: dayDrift, fog: scene.fxKind == "fog")
    let ctx = context(w, h)
    ctx.draw(bg, in: CGRect(x: 0, y: 0, width: w, height: h))
    drawForeground(scene, ctx, W: CGFloat(w), H: CGFloat(h))
    return ctx.makeImage()!
}

/// How much bigger the moving layers are than the screen, so their edges never show.
let liveOversize: CGFloat = 1.06
/// The glow travels further, so its (transparent) layer is bigger still.
let glowOversize: CGFloat = 1.3

/// The wallpaper as layers for live mode: a background without grain and a soft glow (both
/// oversized, they drift), and everything else on a transparent layer that stays still.
func renderLive(_ scene: Scene, w: Int, h: Int) -> (background: CGImage, glow: CGImage, foreground: CGImage) {
    let bw = Int(CGFloat(w) * liveOversize), bh = Int(CGFloat(h) * liveOversize)
    let bg = renderBackground(scene.palette, w: bw, h: bh, seed: layoutSeed, drift: dayDrift,
                              fog: scene.fxKind == "fog", grain: false)
    let glow = renderGlow(scene.palette, w: Int(CGFloat(w) * glowOversize), h: Int(CGFloat(h) * glowOversize), seed: layoutSeed)
    let ctx = context(w, h)
    drawForeground(scene, ctx, W: CGFloat(w), H: CGFloat(h))
    return (bg, glow, ctx.makeImage()!)
}

/// Rain/snow, the grid and all four columns.
private func drawForeground(_ scene: Scene, _ ctx: CGContext, W: CGFloat, H: CGFloat) {
    let p = scene.palette
    ctx.setShouldSmoothFonts(false)
    drawPrecipitation(ctx, kind: scene.fxKind, intensity: scene.fxIntensity, light: luminance(p.base) > 0.5,
                      W: W, H: H, seed: layoutSeed ^ UInt64(Int(now.timeIntervalSince1970 / 900)))

    let c = Canvas(ctx: ctx, W: W, H: H, ink: luminance(p.base) < 0.2 ? "#F3F0EA" : "#121212")
    c.drawGrid()
    c.drawSolarAxis(scene)
    c.drawCalendar(eventDays: c.eventDays(scene.agenda))
    c.drawHero(scene)
    c.drawColour(p)
    c.drawMarkets(scene.quotes)
    let agendaLimit = c.drawWeatherAndMonth(scene)
    if let agenda = scene.agenda { c.drawAgenda(agenda, below: agendaLimit) }
}

// MARK: - Canvas

enum Align { case left, center, right }

func ctFont(_ name: String, _ size: CGFloat) -> CTFont { CTFontCreateWithName(name as CFString, size, nil) }

/// A drawing surface plus the grid every column is laid out on. Sizes scale with screen height.
struct Canvas {
    let ctx: CGContext
    let W: CGFloat, H: CGFloat
    let ink: String

    var xs: [CGFloat] { (0..<5).map { W * (1.0 / 12 + CGFloat($0) * 5 / 24) } }  // the five hairlines
    var colW: CGFloat { W * 5 / 24 }
    var top: CGFloat { H * 0.172 }
    var bottom: CGFloat { H * 0.83 }
    var hair: CGFloat { max(1, (H / 650).rounded()) }
    var pad: CGFloat { colW * 0.072 }
    var small: CGFloat { H * 0.0135 }  // small text size
    var lead: CGFloat { small * 1.22 }  // line spacing for small text
    var rowStep: CGFloat { H * 0.0385 }  // calendar / markets row spacing
    var fMed: CTFont { ctFont("HelveticaNeue-Medium", small) }
    var fBold: CTFont { ctFont("HelveticaNeue-Bold", small) }
    var capSmall: CGFloat { CTFontGetCapHeight(fMed) }
    var textTop: CGFloat { top + small * 0.15 }

    /// One "pixel" of the detail drawing at a 1440 px tall screen; everything scales with height like the type.
    var u: CGFloat { H / 1440 }
    /// A thin stroke: 1 px at 1440, never below one device pixel.
    var thin: CGFloat { max(1, u.rounded()) }

    var inkC: CGColor { cgColor(ink) }
    func inkA(_ a: CGFloat) -> CGColor { cgColor(ink, a) }

    func line(_ s: String, _ f: CTFont, _ color: CGColor, kern: CGFloat = 0) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): f,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
        ]))
    }

    func width(_ l: CTLine) -> CGFloat { CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil)) }

    /// Text with the top of its capitals at `capTop` (measured from the top of the screen).
    /// With `maxWidth` it's cut off with "…" to fit.
    func text(_ s: String, _ font: CTFont? = nil, color: CGColor? = nil, x: CGFloat, capTop: CGFloat,
              align: Align = .left, kern: CGFloat = 0, maxWidth: CGFloat? = nil) {
        let f = font ?? fMed, col = color ?? inkC
        var l = line(s, f, col, kern: kern)
        if let maxWidth {
            l = CTLineCreateTruncatedLine(l, Double(maxWidth), .end, line("…", f, col)) ?? l
        }
        let px = align == .center ? x - width(l) / 2 : align == .right ? x - width(l) : x
        ctx.textPosition = CGPoint(x: px, y: H - (capTop + CTFontGetCapHeight(f)))
        CTLineDraw(l, ctx)
    }

    func drawGrid() {
        ctx.setFillColor(inkA(0.9))
        for x in xs { ctx.fill(CGRect(x: (x - hair / 2).rounded(), y: H - bottom, width: hair, height: bottom - top)) }
    }
}

// MARK: - Line 5: the 24 hour axis

extension Canvas {
    /// Midnight at the top of the fifth hairline, midnight again at the bottom. Sunrise to sunset is
    /// a thicker coral stroke with its times in the right margin, today's meetings are small ticks on
    /// the inside and the current time is a dot.
    func drawSolarAxis(_ scene: Scene) {
        let cal = Calendar.current
        guard let day = cal.dateInterval(of: .day, for: date) else { return }
        let x = xs[4]
        func y(_ t: Date) -> CGFloat {  // from the top of the screen
            let f = min(1, max(0, t.timeIntervalSince(day.start) / day.duration))
            return top + CGFloat(f) * (bottom - top)
        }

        let lat = scene.weather?.lat ?? 59.91, lon = scene.weather?.lon ?? 10.75
        let sun = sunTimes(on: date, lat: lat, lon: lon)
        let lit: (Date, Date)? = sun.map { ($0.rise, $0.set) }
            ?? (sunPosition(at: day.start.addingTimeInterval(day.duration / 2), lat: lat, lon: lon).elevation > 0
                ? (day.start, day.end) : nil)  // polar day: all of it, polar night: none

        let dayW = hair * 2
        if let (rise, set) = lit {
            let coral = cgColor("#F09A73")
            let rect = CGRect(x: (x - dayW / 2).rounded(), y: H - y(set), width: dayW, height: y(set) - y(rise))
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: dayW * 2.5, color: cgColor("#F09A73", 0.10))
            ctx.setFillColor(coral)
            ctx.fill(rect)
            ctx.restoreGState()
            ctx.setFillColor(coral)
            ctx.fill(rect)  // again without the shadow, so the stroke itself stays crisp

            if let sun {
                let hm = formatter("HH:mm")
                let tickX = rect.maxX, tickLen = 4 * u
                let labels = [sun.rise, sun.set].filter { day.contains($0) }
                for (i, t) in labels.enumerated() {
                    // Skip the second label if the two would overlap (a few days around polar day/night).
                    if i == 1, labels.count == 2, y(labels[1]) - y(labels[0]) < lead * 1.2 { continue }
                    let ty = y(t)
                    ctx.setFillColor(inkA(0.45))
                    ctx.fill(CGRect(x: tickX, y: H - ty - thin / 2, width: tickLen, height: thin))
                    text(hm.string(from: t), color: inkA(0.45), x: tickX + tickLen + small * 0.45, capTop: ty - capSmall / 2)
                }
            }
        }

        // Today's meetings: short ticks pointing into column D.
        let todays = (scene.agenda?.month ?? []).filter { !$0.allDay && day.contains($0.start) }
        ctx.setFillColor(inkA(0.9))
        for m in todays {
            let ty = y(m.start)
            ctx.fill(CGRect(x: (x - dayW / 2).rounded() - 4 * u, y: H - ty - thin / 2, width: 4 * u, height: thin))
        }

        if day.contains(now) {
            let r = 4.5 * u, ny = H - y(now)
            ctx.setFillColor(inkC)
            ctx.fillEllipse(in: CGRect(x: x - r, y: ny - r, width: 2 * r, height: 2 * r))
        }
    }
}

// MARK: - Column A: year and month grid

extension Canvas {
    /// Days of the drawn month that have something in the calendar.
    func eventDays(_ agenda: Agenda?) -> Set<Int> {
        let cal = Calendar.current
        guard let month = cal.dateInterval(of: .month, for: date) else { return [] }
        var days = Set<Int>()
        for m in agenda?.month ?? [] {
            // Multi-day events mark every day they cover (end is exclusive).
            var d = cal.startOfDay(for: max(m.start, month.start))
            let last = min(m.end > m.start ? m.end.addingTimeInterval(-1) : m.start, month.end.addingTimeInterval(-1))
            while d <= last {
                days.insert(cal.component(.day, from: d))
                d = cal.date(byAdding: .day, value: 1, to: d)!
            }
        }
        return days
    }

    func drawCalendar(eventDays: Set<Int> = []) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        text(String(comps.year!), x: xs[0] + pad, capTop: textTop)

        let days = cal.range(of: .day, in: .month, for: date)!
        let first = cal.date(from: DateComponents(year: comps.year, month: comps.month, day: 1))!
        let offset = (cal.component(.weekday, from: first) + 5) % 7  // Monday = 0
        let rows = Int(ceil(Double(offset + days.count) / 7))
        let cs = min(H * 0.0449, (colW - 2 * pad) / 7.1)
        func rowTop(_ r: Int) -> CGFloat { bottom - capSmall - CGFloat(rows - r) * rowStep }

        for (j, d) in (nb ? ["M", "T", "O", "T", "F", "L", "S"] : ["M", "T", "W", "T", "F", "S", "S"]).enumerated() {
            text(d, x: xs[0] + pad + CGFloat(j) * cs, capTop: rowTop(0))
        }
        let markToday = cal.isDate(date, inSameDayAs: now) || arg("--date") != nil
        for day in days {
            let idx = offset + day - 1
            let x = xs[0] + pad + CGFloat(idx % 7) * cs, y = rowTop(idx / 7 + 1)
            if day == comps.day! && markToday {
                text("\(day)", fBold, x: x, capTop: y)
                // small superscript dot marking today, like "4•"
                let dotR = small * 0.13
                ctx.setFillColor(inkC)
                ctx.fillEllipse(in: CGRect(x: x + width(line("\(day)", fBold, inkC)) + small * 0.16,
                                           y: H - y - dotR * 2 - small * 0.02, width: dotR * 2, height: dotR * 2))
            } else {
                text("\(day)", color: inkA(day < comps.day! ? 0.45 : 0.9), x: x, capTop: y)
                if eventDays.contains(day) {
                    // A quiet underline: something is planned, but today stays the strongest mark.
                    let w = width(line("\(day)", fMed, inkC))
                    ctx.setFillColor(inkA(0.45))
                    ctx.fill(CGRect(x: (x + w / 2 - w * 0.4).rounded(), y: (H - y - capSmall - capSmall * 0.42).rounded(),
                                    width: (w * 0.8).rounded(), height: thin))
                }
            }
        }
    }
}

// MARK: - Column B: week number and the hero

extension Canvas {
    func drawHero(_ scene: Scene) {
        let week = Calendar(identifier: .iso8601).component(.weekOfYear, from: date)
        text("\(L("Week")) \(week)", x: xs[1] + pad, capTop: textTop)
        switch scene.hero {
        case "daylight": drawDaylight(lat: scene.weather?.lat ?? 59.91, lon: scene.weather?.lon ?? 10.75)
        case "moon": drawMoon()
        case "next": drawNextMeeting(scene.agenda)
        case "year": drawYearProgress()
        default: drawDayNumber()
        }
    }

    private var heroCentre: CGFloat { xs[1] + colW / 2 }

    /// Big centred text standing on the bottom line. Returns its cap top.
    @discardableResult
    private func bigText(_ s: String) -> CGFloat {
        let probe = ctFont("HelveticaNeue-Light", 100)
        let capRatio = CTFontGetCapHeight(probe) / 100
        let probeW = width(line(s, probe, inkC, kern: -3)) / 100
        let size = min(H * 0.382 / capRatio, colW * 0.88 / probeW)
        let f = ctFont("HelveticaNeue-Light", size)
        let l = line(s, f, inkC, kern: -size * 0.03)
        ctx.textPosition = CGPoint(x: heroCentre - width(l) / 2, y: H - bottom)
        CTLineDraw(l, ctx)
        return bottom - CTFontGetCapHeight(f)
    }

    /// Small lines under "Week 45".
    private func caption(_ lines: [String]) {
        for (i, s) in lines.enumerated() {
            text(s, x: xs[1] + pad, capTop: textTop + CGFloat(i + 1) * lead, maxWidth: colW - 2 * pad)
        }
    }

    private func captionBottom(_ n: Int) -> CGFloat { textTop + CGFloat(n) * lead + capSmall }

    /// The day number with the weekday spelled out beneath it, left-aligned on the bottom line.
    private func drawDayNumber() {
        let fDay = ctFont("HelveticaNeue-Light", H * 0.043)
        let dayCap = CTFontGetCapHeight(fDay)
        text(capFirst(formatter("EEEE", locale: uiLocale).string(from: date)), fDay, x: xs[1] + pad,
             capTop: bottom - dayCap, kern: -H * 0.0004)
        let s = String(Calendar(identifier: .gregorian).component(.day, from: date))
        let probe = ctFont("HelveticaNeue-Light", 100)
        let probeW = width(line(s, probe, inkC, kern: -3)) / 100
        let size = min(H * 0.23 / (CTFontGetCapHeight(probe) / 100), (colW - 2 * pad) / probeW)
        let f = ctFont("HelveticaNeue-Light", size)
        let l = line(s, f, inkC, kern: -size * 0.03)
        let baseline = bottom - dayCap - H * 0.045
        let numeralTop = baseline - CTFontGetCapHeight(f)
        drawCoastline(top: textTop + lead * 2.2, bottom: numeralTop + CTFontGetCapHeight(f) * 0.3)
        ctx.textPosition = .zero
        let inkLeft = CTLineGetImageBounds(l, ctx).minX  // optical alignment: the stroke, not the side bearing
        ctx.textPosition = CGPoint(x: xs[1] + pad - inkLeft, y: H - baseline)
        CTLineDraw(l, ctx)
    }

    /// Oslofjorden as a faint contour, from Oslo down past Drøbak to Færder, fitted between the
    /// caption and the top of the numeral. Data: OpenStreetMap, see Coastline.swift.
    private func drawCoastline(top regionTop: CGFloat, bottom regionBottom: CGFloat) {
        guard let lines = oslofjord, !lines.isEmpty else { return }
        let pts = lines.joined()
        let minLon = pts.map(\.x).min()!, maxLon = pts.map(\.x).max()!
        let minLat = pts.map(\.y).min()!, maxLat = pts.map(\.y).max()!
        let k = cos((minLat + maxLat) / 2 * .pi / 180)  // a degree of longitude is shorter up here
        let regionW = colW - 2 * pad, regionH = regionBottom - regionTop
        let scale = min(regionW / ((maxLon - minLon) * k), regionH / (maxLat - minLat))
        let mapW = (maxLon - minLon) * k * scale, mapH = (maxLat - minLat) * scale
        let ox = heroCentre - mapW / 2, oy = regionTop + (regionH - mapH) / 2
        func project(_ p: CGPoint) -> CGPoint {
            CGPoint(x: ox + (p.x - minLon) * k * scale, y: H - (oy + (maxLat - p.y) * scale))
        }

        let path = CGMutablePath()
        for l in lines {
            let smooth = chaikin(l.map(project), passes: 2)
            path.addLines(between: smooth)
        }
        ctx.saveGState()
        ctx.clip(to: CGRect(x: xs[1] + hair, y: 0, width: colW - 2 * hair, height: H))
        ctx.setStrokeColor(inkA(0.10))
        ctx.setLineWidth(thin)
        ctx.setLineJoin(.round); ctx.setLineCap(.round)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Hours of daylight, with an arc showing where the sun is between sunrise and sunset.
    private func drawDaylight(lat: Double, lon: Double) {
        let hm = formatter("HH:mm")
        let today = sunTimes(on: date, lat: lat, lon: lon)
        let yesterday = sunTimes(on: date.addingTimeInterval(-86400), lat: lat, lon: lon)
        let len = today.map { $0.set.timeIntervalSince($0.rise) } ?? 0
        let delta = Int(((len - (yesterday.map { $0.set.timeIntervalSince($0.rise) } ?? len)) / 60).rounded())
        let mins = Int((len / 60).rounded())
        let bigTop = bigText("\(mins / 60):" + String(format: "%02d", mins % 60))
        caption([L("Daylight"), "\(delta >= 0 ? "+" : "−")\(abs(delta)) \(L("min since yesterday"))"])
        guard let t = today else { return }

        let cx = heroCentre
        let horizon = bigTop - H * 0.07
        let r = min(colW * 0.36, horizon - captionBottom(2) - H * 0.06)
        let hUp = H - horizon
        ctx.setStrokeColor(inkA(0.45)); ctx.setLineWidth(hair)
        ctx.move(to: CGPoint(x: cx - r * 1.18, y: hUp)); ctx.addLine(to: CGPoint(x: cx + r * 1.18, y: hUp)); ctx.strokePath()
        ctx.setStrokeColor(inkA(0.9))
        ctx.addArc(center: CGPoint(x: cx, y: hUp), radius: r, startAngle: .pi, endAngle: 0, clockwise: true); ctx.strokePath()
        let f = CGFloat(now.timeIntervalSince(t.rise) / t.set.timeIntervalSince(t.rise))
        if f > 0 && f < 1 {
            let a = CGFloat.pi * (1 - f)
            ctx.setLineWidth(hair * 3)
            ctx.addArc(center: CGPoint(x: cx, y: hUp), radius: r, startAngle: .pi, endAngle: a, clockwise: true); ctx.strokePath()
            let sr = small * 0.5
            ctx.setFillColor(inkC)
            ctx.fillEllipse(in: CGRect(x: cx + r * cos(a) - sr, y: hUp + r * sin(a) - sr, width: sr * 2, height: sr * 2))
        }
        text(hm.string(from: t.rise), x: cx - r, capTop: horizon + small * 0.9, align: .center)
        text(hm.string(from: t.set), x: cx + r, capTop: horizon + small * 0.9, align: .center)
    }

    /// Tonight's moon, drawn as a lit shape inside a hairline circle.
    private func drawMoon() {
        let p = moonPhase(now)
        let illum = Int(((1 - cos(2 * .pi * p)) / 2 * 100).rounded())
        let daysToFull = Int(((0.5 - p + (p > 0.5 ? 1 : 0)) * synodicMonth).rounded())
        let fullF = DateFormatter()
        fullF.locale = uiLocale
        fullF.setLocalizedDateFormatFromTemplate("MMMd")
        caption([L(moonName(p)), "\(illum)% \(L("illuminated"))",
                 daysToFull == 0 ? L("Full moon tonight")
                     : "\(L("Full moon")) \(fullF.string(from: now.addingTimeInterval(Double(daysToFull) * 86400)))"])

        let r = min(colW * 0.40, (bottom - captionBottom(3) - H * 0.08) / 2)
        let c = CGPoint(x: heroCentre, y: H - (bottom - r))
        let disc = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        ctx.setFillColor(inkA(0.07)); ctx.fillEllipse(in: disc)
        ctx.setStrokeColor(inkA(0.9)); ctx.setLineWidth(hair); ctx.strokeEllipse(in: disc)

        // Lit half-disc on one side, closed by the terminator (half an ellipse).
        let k = CGFloat(cos(2 * .pi * p))
        let waxing = p < 0.5
        let path = CGMutablePath()
        if waxing {
            path.addArc(center: c, radius: r, startAngle: .pi / 2, endAngle: -.pi / 2, clockwise: true)
        } else {
            path.addArc(center: c, radius: r, startAngle: .pi / 2, endAngle: 3 * .pi / 2, clockwise: false)
        }
        for i in 0...120 {
            let th = -CGFloat.pi / 2 + .pi * CGFloat(i) / 120
            path.addLine(to: CGPoint(x: waxing ? c.x + r * k * cos(th) : c.x - r * k * cos(th), y: c.y + r * sin(th)))
        }
        path.closeSubpath()
        ctx.setFillColor(inkC); ctx.addPath(path); ctx.fillPath()
    }

    /// Start time of the next meeting, or "Free".
    private func drawNextMeeting(_ agenda: Agenda?) {
        guard let m = agenda?.meetings.first(where: { $0.start > now && !$0.allDay }) else {
            bigText(L("Free"))
            caption([L("No more meetings"), (agenda?.heading ?? L("This week")).lowercased()])
            return
        }
        bigText(formatter("HH:mm").string(from: m.start))
        let cal = Calendar.current
        let mins = Int(m.start.timeIntervalSince(now) / 60)
        let when: String
        if cal.isDateInToday(m.start) {
            when = mins < 60 ? "\(capFirst(L("in"))) \(mins) min"
                : "\(capFirst(L("in"))) \(mins / 60) \(nb ? "t" : "h") \(mins % 60) min"
        } else if cal.isDateInTomorrow(m.start) {
            when = L("Tomorrow")
        } else {
            when = capFirst(formatter("EEEE", locale: uiLocale).string(from: m.start))
        }
        caption(["\(L("Next meeting")) · \(when)", m.title])
    }

    /// How much of the year has gone.
    private func drawYearProgress() {
        let cal = Calendar.current
        let year = Calendar(identifier: .gregorian).component(.year, from: date)
        let doy = cal.ordinality(of: .day, in: .year, for: date)!
        let total = cal.range(of: .day, in: .year, for: date)!.count
        bigText("\(Int((Double(doy) / Double(total) * 100).rounded()))%")
        caption(nb ? ["av \(year) er gått", "Dag \(doy) av \(total) · \(total - doy) igjen"]
                   : ["of \(year) has passed", "Day \(doy) of \(total) · \(total - doy) left"])
    }
}

// MARK: - Column C: colour of the day and markets

extension Canvas {
    func drawColour(_ p: Palette) {
        for (i, s) in [p.name, p.hex, p.words].enumerated() {
            text(s, x: xs[2] + pad, capTop: textTop + CGFloat(i) * lead)
        }
    }

    /// Bottom-aligned with the calendar. Name, a 30 day sparkline in a fixed column, price, change.
    func drawMarkets(_ quotes: [Quote]) {
        guard !quotes.isEmpty else { return }
        let left = xs[2] + pad, right = xs[3] - pad
        let valueRight = left + (right - left) * 0.68
        let available = bottom - capSmall - (textTop + 3 * lead)
        let visible = Array(quotes.prefix(max(1, Int(available / (2 * lead)))))
        let step = min(rowStep, available / CGFloat(visible.count))
        func rowTop(_ r: Int) -> CGFloat { bottom - capSmall - CGFloat(visible.count - r) * step }
        let heading = ctFont("HelveticaNeue-Bold", small * 1.18)
        text(L("Markets"), heading, x: left, capTop: rowTop(0))
        text(formatter("HH:mm").string(from: now), color: inkA(0.55), x: right, capTop: rowTop(0), align: .right)

        // Tab stops: the price column sits halfway between where it used to be and the change column,
        // further right if the longest name plus the sparkline needs it, and never into the change column.
        let sparkW = small * 2.7, sparkH = small * 0.67, nameGap = 14 * u, sparkGap = small * 0.8
        let hasSpark = visible.contains { ($0.history?.count ?? 0) >= 2 }
        let labelW = visible.map { width(line($0.label, fMed, inkC)) }.max()!
        let priceW = visible.map { width(line($0.priceText, fMed, inkC)) }.max()!
        let changeW = visible.map { width(line($0.changeText, fMed, inkC)) }.max()!
        let beforePrice = hasSpark ? nameGap + sparkW + sparkGap : small / 2
        let changeLeft = right - changeW
        let snug = changeLeft - max(small * 0.6, (changeLeft - valueRight) / 2)  // half the old gap
        let priceRight = min(max(snug, left + labelW + beforePrice + priceW), changeLeft - small * 0.6)
        let sparkX = priceRight - priceW - sparkGap - sparkW
        let labelMax = (hasSpark ? sparkX - nameGap : priceRight - priceW - small / 2) - left

        for (i, q) in visible.enumerated() {
            let y = rowTop(i + 1)
            text(q.label, x: left, capTop: y, maxWidth: labelMax)  // only cut with "…" on screens too narrow to fit
            if let h = q.history, h.count >= 2 { sparkline(h, x: sparkX, midY: y + capSmall / 2, w: sparkW, h: sparkH) }
            text(q.priceText, x: priceRight, capTop: y, align: .right)
            text(q.changeText, color: inkA(0.75), x: right, capTop: y, align: .right)
        }
    }

    /// A monochrome line through the closes, scaled to fill the box; flat if they never moved.
    private func sparkline(_ values: [Double], x: CGFloat, midY: CGFloat, w: CGFloat, h: CGFloat) {
        let lo = values.min()!, hi = values.max()!
        let path = CGMutablePath()
        for (i, v) in values.enumerated() {
            let fx = CGFloat(i) / CGFloat(values.count - 1)
            let fy = hi > lo ? CGFloat((v - lo) / (hi - lo)) : 0.5
            let p = CGPoint(x: x + fx * w, y: H - midY - h / 2 + fy * h)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        ctx.saveGState()
        ctx.setStrokeColor(inkA(0.4))
        ctx.setLineWidth(thin)
        ctx.setLineJoin(.round); ctx.setLineCap(.round)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

// MARK: - Column D: weather, month and the week agenda

extension Canvas {
    /// Weather lines at the top and the month in the middle. Returns how far up the agenda may reach.
    func drawWeatherAndMonth(_ scene: Scene) -> CGFloat {
        if let wx = scene.weather, let t = wx.tempC {
            var lines = ["\(t)°  \(wx.desc)"]
            if let f = wx.feelsC, f != t { lines.append("\(L("Feels like")) \(f)°") }
            if !wx.area.isEmpty { lines.append(wx.area) }
            if let note = scene.auroraNote { lines.append(note) }
            for (i, s) in lines.enumerated() { text(s, x: xs[3] + pad, capTop: textTop + CGFloat(i) * lead) }
        }
        let fMonth = ctFont("HelveticaNeue-Light", H * 0.043)
        text(capFirst(formatter("LLLL", locale: uiLocale).string(from: date)), fMonth, x: xs[3] + pad,
             capTop: H * 0.382, kern: -H * 0.0004)
        return H * 0.382 + CTFontGetCapHeight(fMonth) + H * 0.022
    }

    /// Meetings grouped by day, bottom-aligned with the calendar. Finished ones fade, the next one
    /// is bold (with "in 10 min" once it's close), and the earliest rows go first if it doesn't fit.
    func drawAgenda(_ agenda: Agenda, below limit: CGFloat) {
        enum Row { case title(String), day(String, today: Bool), item(time: String, title: String, alpha: CGFloat, bold: Bool, badge: String?) }
        let cal = Calendar.current
        let dayLabel = formatter("EEEE d", locale: uiLocale), hm = formatter("HH:mm")
        let nextIdx = agenda.meetings.firstIndex { $0.end > now && !$0.allDay }

        var rows: [Row] = [.title(agenda.heading)]
        var lastDay: Date?
        for (i, m) in agenda.meetings.enumerated() {
            let d = cal.startOfDay(for: m.start)
            if d != lastDay { rows.append(.day(capFirst(dayLabel.string(from: d)), today: cal.isDate(d, inSameDayAs: now))); lastDay = d }
            rows.append(.item(time: m.allDay ? L("All day") : hm.string(from: m.start), title: m.title,
                              alpha: m.end <= now ? 0.4 : (m.free ? 0.6 : 1), bold: i == nextIdx,
                              badge: i == nextIdx ? reminderBadge(m) : nil))
        }
        if agenda.meetings.isEmpty { rows.append(.item(time: "", title: L("No meetings"), alpha: 0.6, bold: false, badge: nil)) }

        let rowLead = small * 1.6, dayGap = small * 1.2
        func height(_ r: Row, first: Bool) -> CGFloat {
            if first { return 0 }
            if case .day = r { return rowLead + dayGap }
            return rowLead
        }
        func total() -> CGFloat { rows.enumerated().reduce(0) { $0 + height($1.element, first: $1.offset == 0) } }
        let maxHeight = bottom - capSmall - (limit + capSmall + H * 0.06)
        while total() > maxHeight, rows.count > 2 { rows.remove(at: 1) }

        let left = xs[3] + pad, right = xs[4] - pad
        let timeW = width(line("00:00", fMed, inkC)) + small * 1.1
        var y = bottom - capSmall - total()
        for (i, r) in rows.enumerated() {
            y += height(r, first: i == 0)
            switch r {
            case .title(let s):
                text(s, x: left, capTop: y)
            case .day(let s, let today):
                text(s, today ? fBold : fMed, color: inkA(today ? 1 : 0.8), x: left, capTop: y)
            case .item(let time, let title, let alpha, let bold, let badge):
                let f = bold ? fBold : fMed
                text(time, f, color: inkA(alpha), x: left, capTop: y)
                var badgeW: CGFloat = 0
                if let badge {
                    badgeW = width(line(badge, fBold, inkC)) + small * 1.0
                    text(badge, fBold, x: right, capTop: y, align: .right)
                }
                text(title, f, color: inkA(alpha), x: left + timeW, capTop: y, maxWidth: right - left - timeW - badgeW)
            }
        }
    }
}

// MARK: - Shared geometry

/// The embedded Oslofjord GeoJSON as lines of (lon, lat), parsed once.
let oslofjord: [[CGPoint]]? = {
    guard let coords = dig(json(oslofjordGeoJSON.data(using: .utf8)), "geometry", "coordinates") as? [[[Double]]] else { return nil }
    return coords.map { $0.compactMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil } }
}()

/// Chaikin corner cutting: rounds a polyline while keeping its ends.
func chaikin(_ pts: [CGPoint], passes: Int) -> [CGPoint] {
    var p = pts
    for _ in 0..<passes where p.count > 2 {
        var out = [p[0]]
        for i in 0..<(p.count - 1) {
            let a = p[i], b = p[i + 1]
            out.append(CGPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
            out.append(CGPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
        }
        out.append(p[p.count - 1])
        p = out
    }
    return p
}
