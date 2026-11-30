// Profile Picker for Chrome: a headless default browser that sends each link
// to the right Chrome profile.
//
// - Links whose host matches a rule in ~/.config/chrome-profile-picker/rules.json open
//   directly in that rule's Chrome profile.
// - Any other link shows a small picker at the mouse: press 1-9 (or click) to
//   pick a profile, hold ⌥ (or flip the switch) to remember the choice for that
//   site, Esc or click outside to drop the link. The site's icon comes from
//   Chrome's local icon cache, else from https://<host>/favicon.ico.
// - Rules are re-read for every link, so edits apply immediately.
// - Every link is logged (sender app, host, decision) to
//   ~/Library/Logs/ChromeProfilePicker.log. Hosts only, no full URLs.
//
// Build/install: ./scripts/build.sh  ·  Make default browser: ./scripts/build.sh --make-default

import AppKit
import SQLite3

// MARK: - Paths

let home = FileManager.default.homeDirectoryForCurrentUser
let configDir = home.appendingPathComponent(".config/chrome-profile-picker")
let rulesURL = configDir.appendingPathComponent("rules.json")
let logURL = home.appendingPathComponent("Library/Logs/ChromeProfilePicker.log")
let chromeBundleID = "com.google.Chrome"
let chromeDataDir = home.appendingPathComponent("Library/Application Support/Google/Chrome")
let localStateURL = chromeDataDir.appendingPathComponent("Local State")

// MARK: - Logging

func log(_ message: String) {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .current
    let line = "\(formatter.string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: logURL)
    }
}

// MARK: - Chrome profiles

struct Profile {
    let dir: String   // folder name, e.g. "Default", "Profile 1"
    let name: String  // display name, e.g. "Personal"
    var accent: NSColor? = nil  // Chrome's profile color, used for the avatar ring
    var fill: NSColor? = nil    // Chrome's avatar fill, used when there's no picture
}

/// Chrome stores colors as signed 32-bit ARGB integers.
func chromeColor(_ value: Any?) -> NSColor? {
    guard let n = (value as? NSNumber)?.int64Value else { return nil }
    let v = UInt32(truncatingIfNeeded: n)
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

func loadProfiles() -> (profiles: [Profile], lastUsed: String?) {
    guard let data = try? Data(contentsOf: localStateURL),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let profile = json["profile"] as? [String: Any],
          let cache = profile["info_cache"] as? [String: [String: Any]] else {
        return ([], nil)
    }
    var order = (profile["profiles_order"] as? [String]) ?? []
    order = order.filter { cache[$0] != nil }
    for dir in cache.keys.sorted() where !order.contains(dir) { order.append(dir) }
    let profiles = order.map { dir -> Profile in
        let info = cache[dir] ?? [:]
        return Profile(dir: dir, name: (info["name"] as? String) ?? dir,
                       accent: chromeColor(info["profile_color_seed"]) ?? chromeColor(info["profile_highlight_color"]),
                       fill: chromeColor(info["default_avatar_fill_color"]))
    }
    return (profiles, profile["last_used"] as? String)
}

/// The profile's Google account picture, or a colored circle with its initial.
func avatarImage(for profile: Profile) -> NSImage {
    let picture = chromeDataDir.appendingPathComponent(profile.dir).appendingPathComponent("Google Profile Picture.png")
    if let image = NSImage(contentsOf: picture), image.isValid { return image }
    return NSImage(size: NSSize(width: 40, height: 40), flipped: false) { rect in
        (profile.fill ?? .systemGray).setFill()
        NSBezierPath(ovalIn: rect).fill()
        let initial = String(profile.name.prefix(1)).uppercased() as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: NSColor.white]
        let size = initial.size(withAttributes: attrs)
        initial.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
        return true
    }
}

// MARK: - Site icons

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private var faviconCache: [String: NSImage] = [:]

/// Looks the site's icon up in Chrome's own icon cache (every profile's
/// "Favicons" database). Local only: no network, and only for sites you've visited.
func chromeFavicon(host: String, profiles: [Profile]) -> NSImage? {
    if let cached = faviconCache[host] { return cached }
    let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    let hosts = [bare, "www." + bare]
    var best: (width: Int, data: Data)?
    // Only icons Chrome downloaded from a web address. Icons set by extensions or
    // scripts (e.g. Claude in Chrome's orange pointer while it drives a tab) are
    // stored as data: or chrome-extension: URLs and would replace the site's icon.
    // Among real icons: the largest, then the one most of the site's pages use.
    let sql = """
        SELECT b.width, b.image_data, COUNT(*) AS pages
        FROM icon_mapping m
        JOIN favicons f ON f.id = m.icon_id
        JOIN favicon_bitmaps b ON b.icon_id = m.icon_id
        WHERE m.page_url >= ?1 AND m.page_url < ?2
          AND (f.url LIKE 'https://%' OR f.url LIKE 'http://%')
          AND length(b.image_data) > 0
        GROUP BY b.id
        ORDER BY b.width DESC, pages DESC LIMIT 1
        """
    for profile in profiles {
        let path = chromeDataDir.appendingPathComponent(profile.dir).appendingPathComponent("Favicons").path
        guard FileManager.default.fileExists(atPath: path),
              let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { continue }
        var db: OpaquePointer?
        // immutable=1: read without taking locks, so Chrome holding the file open doesn't matter.
        guard sqlite3_open_v2("file:\(encoded)?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            continue
        }
        for h in hosts {
            for scheme in ["https", "http"] {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
                // Range query on the indexed page_url column: every page under scheme://host/.
                sqlite3_bind_text(stmt, 1, "\(scheme)://\(h)/", -1, sqliteTransient)
                sqlite3_bind_text(stmt, 2, "\(scheme)://\(h)0", -1, sqliteTransient)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let width = Int(sqlite3_column_int(stmt, 0))
                    guard let blob = sqlite3_column_blob(stmt, 1) else { continue }
                    if best == nil || width > best!.width {
                        best = (width, Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1))))
                    }
                }
                sqlite3_finalize(stmt)
            }
        }
        sqlite3_close(db)
        if let best, best.width >= 32 { break }  // good enough, skip the other profiles
    }
    guard let data = best?.data, let image = NSImage(data: data), image.isValid else { return nil }
    faviconCache[host] = image
    return image
}

/// Fallback for sites no profile has visited: ask the site itself, first for
/// /favicon.ico, then for the icon its homepage declares. Only the site's root
/// is ever fetched, never the clicked link (that could use up one-time links).
func fetchFavicon(host: String, completion: @escaping (NSImage?) -> Void) {
    func done(_ image: NSImage?) {
        DispatchQueue.main.async {
            if let image { faviconCache[host] = image }
            completion(image)
        }
    }
    func get(_ url: URL, _ handler: @escaping (Data?) -> Void) {
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 2)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            handler(ok ? data : nil)
        }.resume()
    }
    func image(_ data: Data?) -> NSImage? {
        guard let data, let image = NSImage(data: data), image.isValid else { return nil }
        return image
    }
    guard let root = URL(string: "https://\(host)/"), let ico = URL(string: "/favicon.ico", relativeTo: root) else {
        return completion(nil)
    }
    get(ico) { data in
        if let icon = image(data) { return done(icon) }
        get(root) { html in
            guard let html, let page = String(data: html.prefix(200_000), encoding: .utf8) ?? String(data: html.prefix(200_000), encoding: .isoLatin1),
                  let href = declaredIconHref(in: page), let iconURL = URL(string: href, relativeTo: root) else {
                return done(nil)
            }
            get(iconURL.absoluteURL) { done(image($0)) }
        }
    }
}

/// The href of the first <link rel="...icon..."> in an HTML page (prefers apple-touch-icon, it's larger).
func declaredIconHref(in html: String) -> String? {
    guard let linkTag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]),
          let relAttr = try? NSRegularExpression(pattern: "\\brel\\s*=\\s*[\"']?([^\"'>]+)", options: [.caseInsensitive]),
          let hrefAttr = try? NSRegularExpression(pattern: "\\bhref\\s*=\\s*[\"']?([^\"'\\s>]+)", options: [.caseInsensitive]) else {
        return nil
    }
    func capture(_ regex: NSRegularExpression, _ text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
    var best: (rank: Int, href: String)?
    let ns = html as NSString
    for match in linkTag.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
        let tag = ns.substring(with: match.range)
        guard let rel = capture(relAttr, tag)?.lowercased(), rel.contains("icon"),
              let href = capture(hrefAttr, tag) else { continue }
        let rank = rel.contains("apple-touch-icon") ? 2 : 1
        if best == nil || rank > best!.rank { best = (rank, href.replacingOccurrences(of: "&amp;", with: "&")) }
    }
    return best?.href
}

func resolveProfile(_ nameOrDir: String, in profiles: [Profile]) -> Profile? {
    profiles.first { $0.name == nameOrDir } ?? profiles.first { $0.dir == nameOrDir }
}

// MARK: - Rules

struct Rule: Codable {
    var hosts: [String]
    var profile: String
}

struct RulesFile: Codable {
    var rules: [Rule]
    /// "ask" (default): show the picker. "last-used": Chrome's last-used profile.
    /// Anything else: a profile name.
    var fallback: String?
}

/// Written on first run. No rules yet: every link asks, and the picker's
/// "Always use for …" switch (or ⌥) adds rules as you go.
let defaultRules = RulesFile(rules: [], fallback: "ask")

func loadRules() -> RulesFile {
    if let data = try? Data(contentsOf: rulesURL) {
        do {
            return try JSONDecoder().decode(RulesFile.self, from: data)
        } catch {
            log("ERROR rules.json unreadable, using picker for everything: \(error)")
            return RulesFile(rules: [], fallback: "ask")
        }
    }
    saveRules(defaultRules)
    return defaultRules
}

func saveRules(_ rules: RulesFile) {
    try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(rules) else { return }
    try? data.write(to: rulesURL, options: .atomic)
}

/// "youtube.com" matches youtube.com and every subdomain. A leading "*." is allowed.
func hostMatches(_ host: String, _ pattern: String) -> Bool {
    var p = pattern.lowercased().trimmingCharacters(in: .whitespaces)
    if p.hasPrefix("*.") { p.removeFirst(2) }
    guard !p.isEmpty else { return false }
    return host == p || host.hasSuffix("." + p)
}

func siteKey(for host: String) -> String {
    host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

// MARK: - Opening in Chrome

func openInChrome(_ url: URL, profile: Profile?) {
    guard let chromeApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleID) else {
        log("ERROR Google Chrome not found")
        return
    }
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundleID).isEmpty
    let profileArgs = profile.map { ["--profile-directory=\($0.dir)"] } ?? []
    let process = Process()
    if running {
        // Hands the URL to the running Chrome, which opens it in that profile.
        process.executableURL = chromeApp.appendingPathComponent("Contents/MacOS/Google Chrome")
        process.arguments = profileArgs + [url.absoluteString]
    } else {
        // Lets browser-automation extensions (e.g. Claude in Chrome) attach without
        // Chrome's "started debugging this browser" bar.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", chromeApp.path, "--args", "--silent-debugger-extension-api"]
            + profileArgs + [url.absoluteString]
    }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { _ in
        DispatchQueue.main.async {
            NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundleID).first?.activate()
        }
    }
    do {
        try process.run()
    } catch {
        log("ERROR launching Chrome: \(error)")
    }
}

// MARK: - Picker UI

/// Colors from the approved mock-up (design B), for the current appearance.
struct Theme {
    let dark: Bool
    var secondary: NSColor { dark ? NSColor(white: 0.92, alpha: 0.55) : NSColor(srgbRed: 60/255, green: 60/255, blue: 67/255, alpha: 0.62) }
    var tertiary: NSColor { dark ? NSColor(white: 0.92, alpha: 0.32) : NSColor(srgbRed: 60/255, green: 60/255, blue: 67/255, alpha: 0.38) }
    var separator: NSColor { dark ? NSColor(white: 1, alpha: 0.09) : NSColor(white: 0, alpha: 0.08) }
    var keyFill: NSColor { dark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.045) }
    var keyBorder: NSColor { dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.10) }
    var rim: NSColor { dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.12) }
    var selection: NSColor { dark ? NSColor(srgbRed: 10/255, green: 132/255, blue: 1, alpha: 1)
                                  : NSColor(srgbRed: 0, green: 122/255, blue: 1, alpha: 1) }
}

final class PickerPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

/// A small rounded key like ⌥ or 1.
final class KeycapView: NSView {
    private let label: NSTextField
    private let theme: Theme

    init(_ text: String, theme: Theme) {
        label = NSTextField(labelWithString: text)
        self.theme = theme
        label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        let fit = label.fittingSize
        let width = max(18, ceil(fit.width) + 8)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 18))
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 0.5
        label.frame = NSRect(x: 0, y: floor((18 - fit.height) / 2), width: width, height: fit.height)
        addSubview(label)
        setSelected(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ selected: Bool) {
        layer?.backgroundColor = (selected ? NSColor(white: 1, alpha: 0.2) : theme.keyFill).cgColor
        layer?.borderColor = (selected ? NSColor(white: 1, alpha: 0.3) : theme.keyBorder).cgColor
        label.textColor = selected ? .white : theme.secondary
    }
}

/// Profile picture in a thin ring of the profile's Chrome color.
final class AvatarView: NSView {
    private let ring: NSColor

    init(profile: Profile, size: CGFloat) {
        ring = profile.accent ?? .systemGray
        let ringWidth: CGFloat = 1.5
        super.init(frame: NSRect(x: 0, y: 0, width: size + 2 * ringWidth, height: size + 2 * ringWidth))
        wantsLayer = true
        layer?.cornerRadius = frame.width / 2
        layer?.borderWidth = ringWidth
        let image = NSImageView(frame: NSRect(x: ringWidth, y: ringWidth, width: size, height: size))
        image.image = avatarImage(for: profile)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.wantsLayer = true
        image.layer?.cornerRadius = size / 2
        image.layer?.masksToBounds = true
        addSubview(image)
        setSelected(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ selected: Bool) {
        layer?.borderColor = (selected ? NSColor(white: 1, alpha: 0.9) : ring).cgColor
    }
}

final class RowView: NSView {
    var highlighted = false { didSet { update() } }
    var onClick: ((NSEvent.ModifierFlags) -> Void)?
    var onHover: (() -> Void)?
    private let theme: Theme
    private let avatar: AvatarView
    private let nameLabel: NSTextField
    private let lastLabel: NSTextField?
    private let keycap: KeycapView?

    init(frame: NSRect, profile: Profile, shortcut: String?, isLastUsed: Bool, theme: Theme) {
        self.theme = theme
        avatar = AvatarView(profile: profile, size: 20)
        nameLabel = NSTextField(labelWithString: profile.name)
        lastLabel = isLastUsed ? NSTextField(labelWithString: "last used") : nil
        keycap = shortcut.map { KeycapView($0, theme: theme) }
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7

        let midY = frame.height / 2
        avatar.setFrameOrigin(NSPoint(x: 8, y: floor(midY - avatar.frame.height / 2)))
        addSubview(avatar)

        var right = frame.width - 8
        if let keycap {
            keycap.setFrameOrigin(NSPoint(x: right - keycap.frame.width, y: floor(midY - 9)))
            addSubview(keycap)
            right = keycap.frame.minX - 6
        }
        if let lastLabel {
            lastLabel.font = .systemFont(ofSize: 10)
            let fit = lastLabel.fittingSize
            lastLabel.frame = NSRect(x: right - fit.width, y: floor(midY - fit.height / 2), width: fit.width, height: fit.height)
            addSubview(lastLabel)
            right = lastLabel.frame.minX - 8
        }
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        let nameX = avatar.frame.maxX + 9
        let nameH = nameLabel.fittingSize.height
        nameLabel.frame = NSRect(x: nameX, y: floor(midY - nameH / 2), width: right - nameX, height: nameH)
        addSubview(nameLabel)
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func update() {
        layer?.backgroundColor = highlighted ? theme.selection.cgColor : NSColor.clear.cgColor
        nameLabel.textColor = highlighted ? .white : .labelColor
        lastLabel?.textColor = highlighted ? NSColor(white: 1, alpha: 0.7) : theme.tertiary
        keycap?.setSelected(highlighted)
        avatar.setSelected(highlighted)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseDown(with event: NSEvent) { onClick?(event.modifierFlags) }
}

final class Picker: NSObject, NSWindowDelegate {
    private let url: URL
    private let host: String
    private let profiles: [Profile]
    private let lastUsed: String?
    private let completion: (Profile?, Bool) -> Void
    private var panel: PickerPanel!
    private var rows: [RowView] = []
    private var remember: NSSwitch!
    private var siteTile: NSView!
    private var siteIcon: NSImageView!
    private var theme = Theme(dark: true)
    private var selected = 0
    private var finished = false
    private var outsideClickMonitor: Any?
    var cancelReason = "unknown"

    init(url: URL, host: String, profiles: [Profile], preselect: String?, completion: @escaping (Profile?, Bool) -> Void) {
        self.url = url
        self.host = host
        self.profiles = profiles
        self.lastUsed = preselect
        self.completion = completion
        super.init()
        selected = profiles.firstIndex { $0.dir == preselect } ?? 0
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance { self.build() }
        loadSiteIcon()
    }

    private func build() {
        theme = Theme(dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let width: CGFloat = 288, inset: CGFloat = 6, rowH: CGFloat = 30
        let headerH: CGFloat = 34, footerH: CGFloat = 32
        let height = inset + headerH + 1 + 4 + CGFloat(profiles.count) * rowH + 4 + 1 + footerH + 4
        let innerW = width - 2 * inset
        // AppKit's y axis points up; place things by their distance from the top.
        func fromTop(_ y: CGFloat, _ h: CGFloat) -> CGFloat { height - y - h }

        panel = PickerPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.delegate = self
        panel.onKey = { [weak self] in self?.handleKey($0) ?? false }

        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        bg.material = .menu
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        // Behind-window blur ignores the layer's corner radius; a mask image is
        // what actually rounds the blurred background (and the window shadow).
        bg.maskImage = NSImage(size: NSSize(width: 25, height: 25), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
            return true
        }
        bg.maskImage?.capInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        bg.maskImage?.resizingMode = .stretch
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = theme.rim.cgColor
        panel.contentView = bg

        // Header: site icon + host and path.
        var y = inset
        siteTile = NSView(frame: NSRect(x: inset + 8, y: fromTop(y + 7, 20), width: 20, height: 20))
        siteTile.wantsLayer = true
        siteTile.layer?.cornerRadius = 5
        siteIcon = NSImageView(frame: siteTile.bounds.insetBy(dx: 4, dy: 4))
        siteIcon.imageScaling = .scaleProportionallyUpOrDown
        siteTile.addSubview(siteIcon)
        showGlobe()
        bg.addSubview(siteTile)

        let display = siteKey(for: host)
        var path = url.path
        if path == "/" { path = "" }
        if path.hasSuffix("/") { path.removeLast() }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSMutableAttributedString(string: display, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph])
        title.append(NSAttributedString(string: path, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: theme.tertiary, .paragraphStyle: paragraph]))
        let titleLabel = NSTextField(labelWithAttributedString: title)
        titleLabel.maximumNumberOfLines = 1
        let titleX = siteTile.frame.maxX + 10
        let titleH = titleLabel.fittingSize.height
        titleLabel.frame = NSRect(x: titleX, y: siteTile.frame.midY - titleH / 2, width: width - titleX - inset - 8, height: titleH)
        bg.addSubview(titleLabel)
        y += headerH

        bg.addSubview(separator(x: inset + 8, y: fromTop(y, 1), width: innerW - 16))
        y += 1 + 4

        // Profiles.
        for (i, profile) in profiles.enumerated() {
            let row = RowView(frame: NSRect(x: inset, y: fromTop(y, rowH), width: innerW, height: rowH),
                              profile: profile, shortcut: i < 9 ? "\(i + 1)" : nil,
                              isLastUsed: profile.dir == lastUsed, theme: theme)
            row.onHover = { [weak self] in self?.select(i) }
            row.onClick = { [weak self] mods in self?.choose(i, rememberOverride: mods.contains(.option)) }
            bg.addSubview(row)
            rows.append(row)
            y += rowH
        }
        y += 4

        // Footer: remember switch.
        bg.addSubview(separator(x: inset + 8, y: fromTop(y, 1), width: innerW - 16))
        y += 1
        let footerMid = fromTop(y, footerH) + footerH / 2
        remember = NSSwitch()
        remember.controlSize = .mini
        remember.refusesFirstResponder = true
        let switchSize = remember.fittingSize
        remember.frame = NSRect(x: inset + 8, y: floor(footerMid - switchSize.height / 2),
                                width: switchSize.width, height: switchSize.height)
        bg.addSubview(remember)

        let optionKey = KeycapView("⌥", theme: theme)
        optionKey.setFrameOrigin(NSPoint(x: width - inset - 8 - optionKey.frame.width, y: floor(footerMid - 9)))
        bg.addSubview(optionKey)

        let rememberText = NSMutableAttributedString(string: "Always use for ", attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        rememberText.append(NSAttributedString(string: display, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph]))
        let rememberLabel = NSTextField(labelWithAttributedString: rememberText)
        rememberLabel.maximumNumberOfLines = 1
        let labelX = remember.frame.maxX + 8
        let labelH = rememberLabel.fittingSize.height
        rememberLabel.frame = NSRect(x: labelX, y: floor(footerMid - labelH / 2),
                                     width: optionKey.frame.minX - 8 - labelX, height: labelH)
        bg.addSubview(rememberLabel)

        select(selected)
    }

    private func separator(x: CGFloat, y: CGFloat, width: CGFloat) -> NSView {
        let line = NSView(frame: NSRect(x: x, y: y, width: width, height: 1))
        line.wantsLayer = true
        line.layer?.backgroundColor = theme.separator.cgColor
        return line
    }

    private func showGlobe() {
        siteTile.layer?.backgroundColor = NSColor(srgbRed: 0.33, green: 0.36, blue: 0.42, alpha: 1).cgColor
        siteTile.layer?.borderWidth = 0
        siteIcon.frame = siteTile.bounds.insetBy(dx: 4, dy: 4)
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        siteIcon.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        siteIcon.contentTintColor = .white
    }

    private func showFavicon(_ image: NSImage) {
        // A light tile keeps dark logos (GitHub, Vercel, ...) visible in dark mode.
        siteTile.layer?.backgroundColor = NSColor(white: theme.dark ? 0.94 : 1, alpha: 1).cgColor
        siteTile.layer?.borderWidth = 0.5
        siteTile.layer?.borderColor = theme.keyBorder.cgColor
        siteIcon.frame = siteTile.bounds.insetBy(dx: 3, dy: 3)
        siteIcon.contentTintColor = nil
        siteIcon.image = image
    }

    private func loadSiteIcon() {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !host.isEmpty else { return }
        if let icon = chromeFavicon(host: host, profiles: profiles) {
            showFavicon(icon)
            return
        }
        fetchFavicon(host: host) { [weak self] icon in
            guard let self, let icon, !self.finished else { return }
            self.showFavicon(icon)
        }
    }

    var size: NSSize { panel.frame.size }

    /// Shows the picker at the mouse, or at `fixedOrigin` (used by the README
    /// screenshot, which also turns off closing on outside clicks).
    func show(at fixedOrigin: NSPoint? = nil, dismissOnOutsideClick: Bool = true) {
        var origin: NSPoint
        if let fixedOrigin {
            origin = fixedOrigin
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
            origin = NSPoint(x: mouse.x - 20, y: mouse.y - panel.frame.height + 10)
            if let visible = screen?.visibleFrame {
                origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - panel.frame.width - 8)
                origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - panel.frame.height - 8)
            }
        }
        panel.setFrameOrigin(origin)
        // A non-activating panel can take the keyboard without pulling you out of
        // the app you clicked in (it also works over full-screen apps).
        panel.makeKeyAndOrderFront(nil)
        // The window shadow is computed from the drawn content; recompute it once
        // the rounded background is on screen so the corners don't look boxy.
        panel.display()
        panel.invalidateShadow()
        guard dismissOnOutsideClick else { return }
        // Clicks in other apps cancel the picker. Global monitors only see other
        // apps' events, so clicks inside the picker are unaffected.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.cancelReason = "click outside"
            self?.finish(nil, remember: false)
        }
    }

    private func select(_ i: Int) {
        guard rows.indices.contains(i) else { return }
        selected = i
        for (j, row) in rows.enumerated() { row.highlighted = (j == i) }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let optionHeld = event.modifierFlags.contains(.option)
        switch event.keyCode {
        case 53: cancelReason = "esc"; finish(nil, remember: false); return true                 // esc
        case 36, 76: choose(selected, rememberOverride: optionHeld); return true  // return / enter
        case 125: select(min(selected + 1, rows.count - 1)); return true   // down
        case 126: select(max(selected - 1, 0)); return true                // up
        default: break
        }
        // Digits: use the unmodified character so ⌥+1 still reads as "1".
        if let chars = event.charactersIgnoringModifiers, let n = Int(chars), n >= 1, n <= min(9, rows.count) {
            choose(n - 1, rememberOverride: optionHeld)
            return true
        }
        return false
    }

    private func choose(_ i: Int, rememberOverride: Bool) {
        guard profiles.indices.contains(i) else { return }
        finish(profiles[i], remember: rememberOverride || remember.state == .on)
    }

    private func finish(_ profile: Profile?, remember: Bool) {
        guard !finished else { return }
        finished = true
        if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
        outsideClickMonitor = nil
        panel.orderOut(nil)
        completion(profile, remember)
    }

    // The app that sent the link can grab focus back right after the picker
    // appears. Take the keyboard back instead of closing; only Esc or a click
    // outside closes the picker.
    func windowDidResignKey(_ notification: Notification) {
        guard !finished else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.finished else { return }
            self.panel.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var queue: [(URL, String)] = []
    private var picker: Picker?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--demo"), args.count > i + 2 {
            DemoShot.run(dark: args[i + 1] == "dark", output: args[i + 2])
            return
        }
        _ = loadRules()  // creates the default rules file on first run
        if CommandLine.arguments.contains("--make-default") { makeDefault() }
    }

    // Files (e.g. a double-clicked .html) arrive here; URLs come via the Apple Event.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { route(url, sender: "Finder/file") }
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: string) ?? URL(string: string.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "") else {
            log("ERROR could not parse URL from Apple Event")
            return
        }
        var sender = "unknown"
        if let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value, pid > 0,
           let app = NSRunningApplication(processIdentifier: pid) {
            sender = app.bundleIdentifier ?? app.localizedName ?? "pid \(pid)"
        }
        route(url, sender: sender)
    }

    private func route(_ url: URL, sender: String) {
        let host = (url.host ?? "").lowercased()
        let rules = loadRules()
        let (profiles, lastUsed) = loadProfiles()

        if !host.isEmpty, let rule = rules.rules.first(where: { $0.hosts.contains { hostMatches(host, $0) } }) {
            if let profile = resolveProfile(rule.profile, in: profiles) {
                log("from=\(sender) host=\(host) rule -> \(profile.name)")
                openInChrome(url, profile: profile)
                return
            }
            log("WARN rule for \(host) names unknown profile '\(rule.profile)', asking instead")
        }

        let fallback = rules.fallback ?? "ask"
        if fallback == "last-used" || profiles.isEmpty {
            log("from=\(sender) host=\(host) fallback -> last-used")
            openInChrome(url, profile: nil)
            return
        }
        if fallback != "ask", let profile = resolveProfile(fallback, in: profiles) {
            log("from=\(sender) host=\(host) fallback -> \(profile.name)")
            openInChrome(url, profile: profile)
            return
        }

        queue.append((url, sender))
        showNextPicker(profiles: profiles, lastUsed: lastUsed)
    }

    private func showNextPicker(profiles: [Profile]? = nil, lastUsed: String? = nil) {
        guard picker == nil, !queue.isEmpty else { return }
        let (url, sender) = queue.removeFirst()
        let host = (url.host ?? "").lowercased()
        let loaded = profiles.map { ($0, lastUsed) } ?? loadProfiles()
        let picker = Picker(url: url, host: host.isEmpty ? url.absoluteString : host,
                            profiles: loaded.0, preselect: loaded.1) { [weak self] profile, remember in
            guard let self else { return }
            if let profile {
                log("from=\(sender) host=\(host) picked -> \(profile.name)\(remember ? " (remembered)" : "")")
                if remember, !host.isEmpty { self.addRule(host: siteKey(for: host), profile: profile.name) }
                openInChrome(url, profile: profile)
            } else {
                log("from=\(sender) host=\(host) cancelled (\(self.picker?.cancelReason ?? "?"))")
            }
            self.picker = nil
            DispatchQueue.main.async { self.showNextPicker() }
        }
        self.picker = picker
        picker.show()
    }

    private func addRule(host: String, profile: String) {
        var rules = loadRules()
        if let i = rules.rules.firstIndex(where: { $0.profile == profile }) {
            if !rules.rules[i].hosts.contains(host) { rules.rules[i].hosts.append(host) }
        } else {
            rules.rules.append(Rule(hosts: [host], profile: profile))
        }
        saveRules(rules)
    }

    private func makeDefault() {
        // One request covers both: macOS switches http and https together after
        // you confirm (asking again for https only fails with a permission error).
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "http") { error in
            log("make-default: \(error.map { "\($0)" } ?? "ok")")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
