// Talking to macOS: saving and setting wallpapers, re-applying them on Space switches,
// following sunset with dark mode, and the background watcher.

import AppKit
import ImageIO
import UniformTypeIdentifiers

func writeJPEG(_ img: CGImage, to url: URL) -> Bool { writeImage(img, to: url, type: .jpeg) }

private func writeImage(_ img: CGImage, to url: URL, type: UTType) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.93] as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

private func loadImage(_ url: URL) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
}

/// `<prefix>-bg.jpg`, `<prefix>-glow.png` and `<prefix>-fg.png` for the live windows.
func writeLiveLayers(_ scene: Scene, w: Int, h: Int, into dir: URL, prefix: String) {
    let layers = renderLive(scene, w: w, h: h)
    _ = writeImage(layers.background, to: dir.appendingPathComponent("\(prefix)-bg.jpg"), type: .jpeg)
    _ = writeImage(layers.glow, to: dir.appendingPathComponent("\(prefix)-glow.png"), type: .png)
    _ = writeImage(layers.foreground, to: dir.appendingPathComponent("\(prefix)-fg.png"), type: .png)
}

func setWallpaper(_ url: URL, on screen: NSScreen) {
    do {
        try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
            .allowClipping: true,
        ])
    } catch {
        log("setDesktopImageURL failed: \(error)")
    }
}

/// macOS only changes the wallpaper of the Space you're on, so put the latest images back when you switch.
func reapplyLast() {
    guard let s = try? String(contentsOf: appDir.appendingPathComponent("last-files"), encoding: .utf8) else { return }
    let paths = s.components(separatedBy: "\n")
    for (i, screen) in NSScreen.screens.enumerated() where i < paths.count && !paths[i].isEmpty {
        let url = URL(fileURLWithPath: paths[i])
        guard fm.fileExists(atPath: url.path), NSWorkspace.shared.desktopImageURL(for: screen) != url else { continue }
        setWallpaper(url, on: screen)
    }
}

/// Switches macOS to dark mode after sunset and back at sunrise. Only acts when the wanted state
/// changes, so flipping it yourself during the day sticks until the next sunrise or sunset.
func syncDarkMode(wantDark: Bool) {
    let state = appDir.appendingPathComponent("last-appearance")
    let want = wantDark ? "dark" : "light"
    guard (try? String(contentsOf: state, encoding: .utf8)) != want else { return }
    try? want.write(to: state, atomically: true, encoding: .utf8)
    var err: NSDictionary?
    NSAppleScript(source: "tell application \"System Events\" to tell appearance preferences to set dark mode to \(wantDark)")?
        .executeAndReturnError(&err)
    if let err {
        log("dark mode switch failed; allow daywall under Privacy & Security → Automation → System Events (\(err))")
    } else {
        log("switched to \(want) mode")
    }
}

// MARK: - Live desktop

/// Windows just above the system wallpaper and below the desktop icons, on every Space, showing the
/// wallpaper with a slow drift: the background and a soft glow move in opposite directions while
/// the grain, text and grid stay still. The lock screen keeps the plain wallpaper image.
///
/// The motion is so slow that it's stepped twice a second (each step is a fraction of a pixel) instead
/// of animated, which keeps the window server from redrawing the whole screen at 120 Hz. Nothing
/// moves while the desktop is completely covered.
final class LiveDesktop {
    private var windows: [NSWindow] = []
    private var loaded = ""
    private let start = Date()
    private var timer: Timer?

    func rebuild() {
        windows.forEach { $0.orderOut(nil) }
        windows = NSScreen.screens.map(makeWindow)
        loaded = ""
        reload()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.step() }
    }

    /// Picks up the layers the renderer just wrote, with a slow crossfade.
    func reload() {
        let version = (try? String(contentsOf: appDir.appendingPathComponent("live-version"), encoding: .utf8)) ?? ""
        guard !version.isEmpty, version != loaded else { return }
        loaded = version
        for (i, win) in windows.enumerated() {
            for name in ["bg", "glow", "fg"] {
                let ext = name == "bg" ? "jpg" : "png"
                guard let layer = layer(name, in: win),
                      let img = loadImage(appDir.appendingPathComponent("live-\(i)-\(name).\(ext)")) else { continue }
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 2
                layer.add(fade, forKey: kCATransition)
                layer.contents = img
            }
            win.orderFront(nil)
        }
    }

    /// Moves the layers along slow, never-quite-repeating paths (different periods per axis).
    private func step() {
        let t = Date().timeIntervalSince(start)
        /// Eases back and forth between -1 and 1, taking `half` seconds each way.
        func wave(_ half: Double) -> CGFloat {
            let ph = t.truncatingRemainder(dividingBy: 2 * half) / half
            let x = CGFloat(ph <= 1 ? ph : 2 - ph)
            return -1 + 2 * x * x * (3 - 2 * x)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for win in windows where win.occlusionState.contains(.visible) {
            guard let bg = layer("bg", in: win), let glow = layer("glow", in: win), let root = win.contentView?.layer else { continue }
            let W = root.bounds.width, H = root.bounds.height, mid = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
            bg.position = CGPoint(x: mid.x + 0.012 * W * wave(85), y: mid.y + 0.010 * H * wave(115))
            bg.setAffineTransform(CGAffineTransform(scaleX: 1.01 + 0.01 * wave(140), y: 1.01 + 0.01 * wave(140)))
            glow.position = CGPoint(x: mid.x - 0.06 * W * wave(100), y: mid.y + 0.05 * H * wave(130))
            glow.opacity = Float(0.75 + 0.25 * wave(90))
        }
        CATransaction.commit()
    }

    private func layer(_ name: String, in win: NSWindow) -> CALayer? {
        win.contentView?.layer?.sublayers?.first { $0.name == name }
    }

    private func makeWindow(for screen: NSScreen) -> NSWindow {
        let win = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.setFrame(screen.frame, display: false)
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.isReleasedWhenClosed = false
        win.isOpaque = false
        win.backgroundColor = .clear  // the normal wallpaper shows through until the layers are loaded

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        win.contentView = view
        let root = view.layer!
        root.masksToBounds = true
        let bounds = root.bounds
        let grow = (liveOversize - 1) / 2
        for name in ["bg", "glow", "grain", "fg"] {
            let l = CALayer()
            l.name = name
            l.contentsScale = screen.backingScaleFactor
            l.contentsGravity = .resize
            let g = name == "glow" ? (glowOversize - 1) / 2 : grow
            l.frame = ["bg", "glow"].contains(name) ? bounds.insetBy(dx: -bounds.width * g, dy: -bounds.height * g) : bounds
            root.addSublayer(l)
        }
        layer("grain", in: win)?.backgroundColor = grainPattern(scale: screen.backingScaleFactor)
        win.orderFront(nil)
        return win
    }

    /// A tiling film grain that stays still while the colours move underneath.
    private func grainPattern(scale: CGFloat) -> CGColor {
        let n = 512
        var rng = SplitMix(state: 42)
        var px = [UInt8](repeating: 0, count: n * n * 4)
        for i in 0..<(n * n) {
            let v = rng.unit()
            let a = UInt8(abs(v - 0.5) * 2 * 0.07 * 255)  // premultiplied: white or black at a few % alpha
            let c = v > 0.5 ? a : 0
            px[i * 4] = c; px[i * 4 + 1] = c; px[i * 4 + 2] = c; px[i * 4 + 3] = a
        }
        let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: CGFloat(n) / scale, height: CGFloat(n) / scale))
        return NSColor(patternImage: image).cgColor
    }
}

// MARK: - Watcher (--watch)

/// Runs the one-shot renderer as a child process, one at a time.
final class Watcher {
    let exe: URL
    var running = false
    var pending: [String]?
    var onFinish: () -> Void = {}

    init(exe: URL) { self.exe = exe }

    func run(_ args: [String] = []) {
        if running {
            if pending == nil || args.isEmpty { pending = args }  // a full run beats a re-apply
            return
        }
        running = true
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.terminationHandler = { _ in
            DispatchQueue.main.async {
                self.running = false
                self.onFinish()
                if let next = self.pending { self.pending = nil; self.run(next) }
            }
        }
        do { try p.run() } catch { running = false; log("could not start renderer: \(error)") }
    }
}

/// Stays running (started by the LaunchAgent): redraws every 5 minutes, after wake and when
/// displays change, and re-applies the current images when you switch Space.
func runWatcher() -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)  // no Dock icon, but allowed to show the live windows
    let w = Watcher(exe: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    let live = liveMode ? LiveDesktop() : nil
    live?.rebuild()
    w.onFinish = { live?.reload() }
    let ws = NSWorkspace.shared.notificationCenter
    ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { w.run() }  // give the network a moment
    }
    ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in w.run() }
    ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
        w.run(["--reapply"])
    }
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                           object: nil, queue: .main) { _ in
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { live?.rebuild(); w.run() }
    }
    Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in w.run() }
    log("watching: every 5 min, after wake, on display and Space changes")
    w.run()
    app.run()
    exit(0)
}
