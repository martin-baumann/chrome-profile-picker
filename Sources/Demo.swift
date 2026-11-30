import AppKit

/// Renders the README screenshot: `ProfilePicker --demo <dark|light> <out.png>`
/// (run via ./scripts/screenshot.sh). Shows the real picker with made-up
/// profiles over a gradient backdrop, captures it with screencapture and quits.
/// Never reads, shows or changes real Chrome profiles, rules or logs.
enum DemoShot {
    private static var keepAlive: [AnyObject] = []

    static func run(dark: Bool, output: String) {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        func color(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        // Folder names that don't exist, so avatars fall back to colored initials.
        let profiles = [
            Profile(dir: "demo-1", name: "Personal", accent: color(0x8AB4F8), fill: color(0x1A73E8)),
            Profile(dir: "demo-2", name: "Work", accent: color(0x81C995), fill: color(0x188038)),
            Profile(dir: "demo-3", name: "Client – Acme", accent: color(0xD7AEFB), fill: color(0x9334E6)),
            Profile(dir: "demo-4", name: "Side project", accent: color(0xFCAD70), fill: color(0xE8710A)),
        ]
        let url = URL(string: "https://github.com/martin-baumann/chrome-profile-picker")!
        let picker = Picker(url: url, host: "github.com", profiles: profiles, preselect: "demo-1") { _, _ in }

        let pad = NSSize(width: 56, height: 48)
        let screen = NSScreen.screens[0].frame
        let size = NSSize(width: picker.size.width + 2 * pad.width, height: picker.size.height + 2 * pad.height)
        let frame = NSRect(x: round(screen.midX - size.width / 2), y: round(screen.midY - size.height / 2),
                           width: size.width, height: size.height)

        let backdrop = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        backdrop.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)
        backdrop.isOpaque = true
        backdrop.hasShadow = false
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        let gradient = CAGradientLayer()
        gradient.frame = view.bounds
        gradient.colors = (dark ? [0x3A3F55, 0x1D2030, 0x121318] : [0xE3E9F6, 0xCAD4E7, 0xB4BED4]).map { color(UInt32($0)).cgColor }
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        view.layer?.addSublayer(gradient)
        backdrop.contentView = view
        backdrop.orderFrontRegardless()

        picker.show(at: NSPoint(x: frame.minX + pad.width, y: frame.minY + pad.height), dismissOnOutsideClick: false)
        keepAlive = [picker, backdrop]

        // Give the site icon time to load, then capture the backdrop's rectangle
        // (screencapture counts from the top-left of the main display).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let rect = "\(Int(frame.minX)),\(Int(screen.height - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-R", rect, output]
            try? capture.run()
            capture.waitUntilExit()
            NSApp.terminate(nil)
        }
    }
}
