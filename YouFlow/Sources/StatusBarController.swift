import AppKit

/// Read-only view of AppState used by the status bar menu. Keeps the
/// controller decoupled from the concrete app-state type.
@MainActor
protocol StatusInfoProvider: AnyObject {
    /// One-line state summary, e.g. "Dictation Ready".
    var statusTitle: String { get }
    /// Current permission snapshot.
    var permissionState: PermissionState { get }
    /// Extra context line (engine/backend description), may be nil.
    var detailLine: String? { get }
    /// Opens the most relevant System Settings privacy pane.
    func openSettingsRequested()
    /// The dictation language, switchable straight from the menu.
    var dictationLanguage: SpeechLanguage { get set }
    /// There is a transcript to paste again.
    var canPasteLastDictation: Bool { get }
    /// Re-pastes the newest transcript into the app in front.
    func pasteLastDictationRequested()
    /// A newer release on GitHub, if the update check found one.
    var availableUpdate: UpdateChecker.Release? { get }
    /// Opens the file picker for a voice note.
    func transcribeFileRequested()
}

/// Owns the NSStatusItem: a small mic glyph plus the status menu described in
/// the product spec (state line, permission rows, Open Settings, Quit).
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private weak var provider: StatusInfoProvider?

    override private init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
    }

    static func makeController() -> StatusBarController {
        StatusBarController()
    }

    func install(provider: StatusInfoProvider) {
        self.provider = provider

        let button = statusItem.button
        button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "UFlow dictation")
        button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.delegate = self
        // Items carry their own enabled state ("Paste Last Dictation" with
        // nothing to paste); auto-enabling would switch every targeted item on.
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    /// The menu bar item is secondary now, so it can be switched off entirely
    /// without affecting the window or the global hotkey.
    func setVisible(_ visible: Bool) {
        statusItem.isVisible = visible
    }

    /// Updates the glyph to reflect the current state without rebuilding UI.
    func refreshIcon(isRecording: Bool, isError: Bool, updateWaiting: Bool = false) {
        let symbol: String
        switch (isRecording, isError) {
        case (true, _): symbol = "mic.fill"
        case (_, true): symbol = "exclamationmark.triangle"
        default: symbol = "mic"
        }
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: "UFlow dictation") else { return }
        guard updateWaiting, !isRecording else {
            glyph.isTemplate = true
            statusItem.button?.image = glyph
            return
        }
        statusItem.button?.image = Self.badged(glyph)
    }

    /// The mic in the menu bar's own text colour, plus a small orange dot:
    /// drawn at display time so it follows light and dark menu bars.
    static func badged(_ glyph: NSImage) -> NSImage {
        let size = NSSize(width: glyph.size.width + 3, height: glyph.size.height)
        let badged = NSImage(size: size, flipped: false) { rect in
            let tinted = glyph.copy() as! NSImage
            tinted.lockFocus()
            NSColor.labelColor.set()
            NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
            tinted.unlockFocus()
            tinted.draw(in: NSRect(origin: .zero, size: glyph.size))
            let dot = NSRect(x: rect.maxX - 6, y: rect.maxY - 6, width: 6, height: 6)
            NSColor(red: 0.96, green: 0.27, blue: 0.16, alpha: 1).setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        badged.isTemplate = false
        badged.accessibilityDescription = "UFlow dictation — update available"
        return badged
    }

    #if DEBUG
    /// `--icon-test <out.png>`: the update-waiting icon on light and dark bars, 8x.
    static func renderIconTest(to path: String) {
        guard let glyph = NSImage(systemSymbolName: "mic", accessibilityDescription: nil) else { return }
        let icon = badged(glyph)
        let scale: CGFloat = 8, pad: CGFloat = 4
        let cell = NSSize(width: (icon.size.width + pad * 2) * scale, height: (icon.size.height + pad * 2) * scale)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(cell.width * 2), pixelsHigh: Int(cell.height),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (i, name) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let origin = CGFloat(i) * cell.width
                (i == 0 ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.15, alpha: 1)).setFill()
                NSRect(x: origin, y: 0, width: cell.width, height: cell.height).fill()
                icon.draw(in: NSRect(x: origin + pad * scale, y: pad * scale,
                                     width: icon.size.width * scale, height: icon.size.height * scale))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    #endif

    // MARK: - Menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        guard let provider else { return }

        let titleItem = NSMenuItem(title: provider.statusTitle, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)

        if let detail = provider.detailLine {
            let detailItem = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
            detailItem.isEnabled = false
            menu.addItem(detailItem)
        }

        if let update = provider.availableUpdate {
            let item = NSMenuItem(title: "Update Available: UFlow \(update.version)…",
                                  action: #selector(updateClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = update.page
            item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
            menu.addItem(item)
        }

        // For when a paste didn't land. The key equivalent only shows the
        // global shortcut (registered separately); it does nothing on its own.
        menu.addItem(.separator())
        let combo = GlobalShortcut.Combo.pasteLast
        let pasteLast = NSMenuItem(
            title: "Paste Last Dictation",
            action: #selector(pasteLastClicked),
            keyEquivalent: combo.keyEquivalent
        )
        pasteLast.keyEquivalentModifierMask = combo.modifierMask
        pasteLast.target = self
        pasteLast.isEnabled = provider.canPasteLastDictation
        menu.addItem(pasteLast)

        let voiceNote = NSMenuItem(title: "Transcribe Voice Note…", action: #selector(voiceNoteClicked), keyEquivalent: "")
        voiceNote.target = self
        voiceNote.image = NSImage(systemSymbolName: "waveform.badge.plus", accessibilityDescription: nil)
        menu.addItem(voiceNote)

        // One click from any app: the language is the setting people change
        // most, so it sits right under the status line.
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Language"))
        for language in SpeechLanguage.allCases {
            let item = NSMenuItem(title: language.label, action: #selector(languageClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = language.rawValue
            item.state = provider.dictationLanguage == language ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        for row in provider.permissionState.summaryLines {
            let value = row.granted ? "Granted" : "Missing"
            let item = NSMenuItem(title: "\(row.name): \(value)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        // A Mac mini has no built-in mic: say so here, not only after a
        // failed dictation.
        let inputName = AudioInput.current()
        let input = NSMenuItem(title: inputName.map { "Input: \($0)" } ?? "No microphone connected",
                               action: inputName == nil ? #selector(soundSettingsClicked) : nil, keyEquivalent: "")
        input.target = self
        input.isEnabled = inputName == nil
        if inputName == nil {
            input.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        }
        menu.addItem(input)

        menu.addItem(.separator())

        let open = NSMenuItem(title: "Open UFlow", action: #selector(openWindowClicked), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let settings = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettingsClicked),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)

        let privacy = NSMenuItem(
            title: "Privacy Settings\u{2026}",
            action: #selector(openPrivacyClicked),
            keyEquivalent: ""
        )
        privacy.target = self
        menu.addItem(privacy)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit UFlow", action: #selector(quitClicked), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: - Actions

    /// Brings the main window forward, creating it again if it was closed.
    @objc private func voiceNoteClicked() {
        provider?.transcribeFileRequested()
    }

    /// Installs the update with the one-line installer, in a Terminal window
    /// the person can watch. A .dmg downloaded in a browser carries a
    /// quarantine flag, and Gatekeeper then refuses UFlow ("UFlow Not
    /// Opened") because it isn't notarized; curl sets no such flag. Falls
    /// back to the release page if Terminal can't be opened.
    @objc private func updateClicked(_ sender: NSMenuItem) {
        guard let page = sender.representedObject as? URL else { return }
        UpdateInstaller.install(fallback: page)
    }

    @objc private func soundSettingsClicked() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWindowClicked() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            // The Window scene was closed; AppKit recreates it on reopen.
            NSApp.sendAction(#selector(NSApplication.arrangeInFront(_:)), to: nil, from: nil)
        }
    }

    /// Opens the app's own Settings scene (Cmd+comma) from AppKit.
    ///
    /// Sending `showSettingsWindow:` down the responder chain *reports success*
    /// and then opens nothing, so the usual fallback never fires and the item
    /// silently does nothing. SwiftUI owns the Settings scene, so the reliable
    /// way in is to fire the app menu's own Settings item.
    @objc private func openSettingsClicked() {
        NSApp.activate(ignoringOtherApps: true)

        if let (menu, index) = Self.settingsMenuItem() {
            menu.performActionForItem(at: index)
            return
        }

        // Only reached if the app menu has not been built yet.
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    /// Locates the Settings item in the application menu. Matched by prefix
    /// because the system titles it "Settings…" on current macOS and
    /// "Preferences…" on older ones, and localizes both.
    private static func settingsMenuItem() -> (NSMenu, Int)? {
        guard let appMenu = NSApp.mainMenu?.item(at: 0)?.submenu else { return nil }
        appMenu.update()
        for (index, item) in appMenu.items.enumerated()
        where item.keyEquivalent == "," && item.keyEquivalentModifierMask == .command {
            return (appMenu, index)
        }
        return nil
    }

    /// The System Settings privacy pane, which is a different thing entirely.
    @objc private func openPrivacyClicked() {
        provider?.openSettingsRequested()
    }

    @objc private func pasteLastClicked() {
        provider?.pasteLastDictationRequested()
    }

    @objc private func languageClicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let language = SpeechLanguage(rawValue: raw) else { return }
        provider?.dictationLanguage = language
    }

    @objc private func quitClicked() {
        Log.app.info("Quit requested from status menu")
        NSApp.terminate(nil)
    }
}

/// Runs scripts/install.sh from GitHub in Terminal: it quits this copy,
/// installs the latest release to /Applications and opens it again.
enum UpdateInstaller {
    /// The one install action every update prompt uses (menu, window strip,
    /// notification): the installer in Terminal, or the release page if
    /// Terminal can't be opened.
    @MainActor static func install(fallback page: URL) {
        if !runInTerminal() { NSWorkspace.shared.open(page) }
    }

    static let command = "curl -fsSL https://raw.githubusercontent.com/Wasik-Yousha/UFlow/main/scripts/install.sh | bash"

    static func runInTerminal() -> Bool {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("Update UFlow.command")
        let body = "#!/bin/bash\nclear\necho 'Updating UFlow...'\n\(command)\necho\necho 'Done. You can close this window.'\n"
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        } catch {
            return false
        }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return false }
        NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}

import UserNotifications

/// One macOS notification per new version, "UFlow 1.5.3 is available";
/// clicking it installs. Asks for notification permission the first time
/// there is something to say.
final class UpdateNotifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = UpdateNotifier()
    private static let notifiedKey = "updates.notifiedVersion"
    private var page: URL?

    @MainActor func announce(_ release: UpdateChecker.Release) {
        page = release.page
        guard UserDefaults.standard.string(forKey: Self.notifiedKey) != release.version else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "UFlow \(release.version) is available"
            content.body = "Click to install. It takes about a minute; your settings and permissions stay."
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "uflow.update.\(release.version)", content: content, trigger: nil))
            DispatchQueue.main.async { UserDefaults.standard.set(release.version, forKey: Self.notifiedKey) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async {
            if let page = self.page { UpdateInstaller.install(fallback: page) }
            done()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
