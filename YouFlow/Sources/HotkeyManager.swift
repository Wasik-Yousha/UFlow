import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Global push-to-talk trigger manager.
///
/// Default trigger: hold **Fn/Globe** alone — the simplest possible gesture.
/// A modifier alone only fires after `holdDelay`, so a quick Fn tap is left
/// to macOS's own Globe-key action (Emoji & Symbols by default) and only a
/// deliberate hold dictates. Pairing the modifier with a letter fires at once.
///
/// Implementation notes:
/// - A session-level `CGEventTap` observes `keyDown`, `keyUp`, and
///   `flagsChanged`. The tap is active (not listen-only) so the chord's Y can be
///   swallowed — otherwise holding Fn+Y types a literal "y" into whatever text
///   field is focused. Only the chord's own Y is consumed: plain Y typing and
///   the Fn flag itself always pass through untouched.
/// - Fn is NOT modeled as a plain keyDown: it is tracked via `flagsChanged`
///   events carrying `keyCode == kVK_Function (63)` and the
///   `.maskSecondaryFn` flag, with explicit edge detection so repeated events
///   cannot start overlapping sessions.
/// - The trigger fires exactly once on the DOWN edge (Fn down AND Y down) and
///   exactly once on the UP edge (either key lifts).
/// - The trigger is data-driven (`HotkeyTrigger`), so the combination can be
///   changed later without touching the state machine.
/// - When Secure Event Input is active, macOS stops delivering events to taps;
///   the manager simply goes quiet, which is the desired behavior around
///   password fields.
@MainActor
final class HotkeyManager {
    /// Describes the push-to-talk combination. Set from Settings.
    struct Trigger: Equatable {
        /// The modifier key tracked via `flagsChanged`. Fn/Globe by default:
        /// it has no system binding of its own when paired with a letter.
        var modifierKeyCode: Int = kVK_Function
        /// The letter that completes the chord. `nil` means the modifier is
        /// the whole trigger — the default: holding Fn alone with no paired key.
        var triggerKeyCode: Int? = nil

        /// The event flag the chosen modifier raises (either side of the
        /// keyboard). Driven off the key code so the two can never disagree.
        var modifierFlag: CGEventFlags { Self.modifier(modifierKeyCode).flag }

        var displayName: String {
            guard let triggerKeyCode else { return Self.modifierName(modifierKeyCode) }
            return "\(Self.modifierName(modifierKeyCode)) + \(Self.keyName(triggerKeyCode))"
        }

        /// One choice in Settings → Hold. A plain "Option" answers to either
        /// Option key; "Right Option" only to the right one, which leaves the
        /// left one free for typing accents and shortcuts.
        struct Modifier {
            let code: Int
            let name: String
            let flag: CGEventFlags
            /// The physical keys that count as this modifier.
            let keyCodes: [Int]
            /// Device-dependent flag bit (IOLLEvent.h `NX_DEVICER*KEYMASK`)
            /// for a one-side choice, nil when either side counts.
            let sideBit: UInt64?
        }

        static let modifierKeys: [Modifier] = [
            Modifier(code: kVK_Function, name: "Fn / Globe", flag: .maskSecondaryFn,
                     keyCodes: [kVK_Function], sideBit: nil),
            Modifier(code: kVK_RightOption, name: "Right Option", flag: .maskAlternate,
                     keyCodes: [kVK_RightOption], sideBit: 0x40),
            Modifier(code: kVK_RightCommand, name: "Right Command", flag: .maskCommand,
                     keyCodes: [kVK_RightCommand], sideBit: 0x10),
            Modifier(code: kVK_RightControl, name: "Right Control", flag: .maskControl,
                     keyCodes: [kVK_RightControl], sideBit: 0x2000),
            Modifier(code: kVK_RightShift, name: "Right Shift", flag: .maskShift,
                     keyCodes: [kVK_RightShift], sideBit: 0x04),
            Modifier(code: kVK_Control, name: "Control", flag: .maskControl,
                     keyCodes: [kVK_Control, kVK_RightControl], sideBit: nil),
            Modifier(code: kVK_Option, name: "Option", flag: .maskAlternate,
                     keyCodes: [kVK_Option, kVK_RightOption], sideBit: nil),
            Modifier(code: kVK_Command, name: "Command", flag: .maskCommand,
                     keyCodes: [kVK_Command, kVK_RightCommand], sideBit: nil),
            Modifier(code: kVK_Shift, name: "Shift", flag: .maskShift,
                     keyCodes: [kVK_Shift, kVK_RightShift], sideBit: nil),
        ]

        static func modifier(_ code: Int) -> Modifier {
            modifierKeys.first { $0.code == code } ?? modifierKeys[0]
        }

        static func modifierName(_ code: Int) -> String { modifier(code).name }

        /// The keys that can complete a chord, in keyboard order. Codes are
        /// physical positions (QWERTY names).
        static let chordKeys: [(code: Int, name: String)] = [
            (kVK_Space, "Space"),
            (kVK_ANSI_Q, "Q"), (kVK_ANSI_W, "W"), (kVK_ANSI_E, "E"), (kVK_ANSI_R, "R"),
            (kVK_ANSI_T, "T"), (kVK_ANSI_Y, "Y"), (kVK_ANSI_U, "U"), (kVK_ANSI_I, "I"),
            (kVK_ANSI_O, "O"), (kVK_ANSI_P, "P"), (kVK_ANSI_A, "A"), (kVK_ANSI_S, "S"),
            (kVK_ANSI_D, "D"), (kVK_ANSI_F, "F"), (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"),
            (kVK_ANSI_J, "J"), (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"), (kVK_ANSI_Z, "Z"),
            (kVK_ANSI_X, "X"), (kVK_ANSI_C, "C"), (kVK_ANSI_V, "V"), (kVK_ANSI_B, "B"),
            (kVK_ANSI_N, "N"), (kVK_ANSI_M, "M"),
            (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"),
            (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"),
            (kVK_ANSI_9, "9"), (kVK_ANSI_0, "0"),
            (kVK_F1, "F1"), (kVK_F2, "F2"), (kVK_F3, "F3"), (kVK_F4, "F4"),
            (kVK_F5, "F5"), (kVK_F6, "F6"), (kVK_F7, "F7"), (kVK_F8, "F8"),
            (kVK_F9, "F9"), (kVK_F10, "F10"), (kVK_F11, "F11"), (kVK_F12, "F12"),
        ]

        static func keyName(_ code: Int) -> String {
            chordKeys.first { $0.code == code }?.name ?? "?"
        }

        /// The chosen modifier is held, judging by an event's flags alone.
        func modifierHeld(flags: CGEventFlags) -> Bool {
            let modifier = Self.modifier(modifierKeyCode)
            if let bit = modifier.sideBit { return flags.rawValue & bit != 0 }
            return flags.contains(modifier.flag)
        }

        /// Shift + a letter or digit would swallow every capital you type.
        static func chordKeys(for modifierCode: Int) -> [(code: Int, name: String)] {
            let flag = modifier(modifierCode).flag
            guard flag == .maskShift else { return chordKeys }
            return chordKeys.filter { $0.name == "Space" || $0.name.hasPrefix("F") && $0.name.count > 1 }
        }

        /// Is this flagsChanged event the chosen modifier, and is it now down?
        /// nil when the event is about another key.
        func modifierState(keyCode: Int, flags: CGEventFlags) -> Bool? {
            let modifier = Self.modifier(modifierKeyCode)
            guard modifier.keyCodes.contains(keyCode) else { return nil }
            return modifierHeld(flags: flags)
        }
    }

    private(set) var trigger = Trigger()

    /// Swaps the chord. Chord state is reset so a half-held old combination
    /// cannot leave the manager thinking a key is still down.
    func setTrigger(_ newValue: Trigger) {
        guard newValue != trigger else { return }
        trigger = newValue
        resetChordState()
        Log.hotkey.info("Trigger set to \(newValue.displayName, privacy: .public)")
    }

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    // Raw key states (main thread only — the tap source is added to the main run loop).
    // Every change re-decides whether the hardware poller should run.
    private var isModifierDown = false {
        didSet {
            // A fresh press: the poller must see the key held again before it
            // may conclude it was released (see `reconcileWithHardware`).
            if isModifierDown, !oldValue { modifierSeenHeld = Self.hardwareModifierHeld(trigger) }
            updatePolling()
        }
    }
    private var isTriggerKeyDown = false {
        didSet {
            if isTriggerKeyDown, !oldValue, let code = trigger.triggerKeyCode {
                triggerKeySeenHeld = Self.hardwareKeyHeld(code)
            }
            updatePolling()
        }
    }
    private var isActive = false { didSet { updatePolling() } }

    /// How long a modifier alone must be held before dictation starts. Shorter
    /// than this is a tap and belongs to the system (Fn → emoji picker).
    /// ponytail: fixed delay — the calibration knob if taps start dictating
    /// (raise it) or holds feel sluggish (lower it).
    static let holdDelay: TimeInterval = 0.3

    /// Key code some Apple keyboards send for the Globe key alongside the
    /// usual Fn flag change.
    static let globeKeyCode: Int64 = 179

    /// Settings' "press to test" light: true while the chosen keys are held.
    var onKeysHeldChange: ((Bool) -> Void)?
    private var keysHeld = false {
        didSet { if keysHeld != oldValue { onKeysHeldChange?(keysHeld) } }
    }
    private var holdTimer: Timer? { didSet { updatePolling() } }

    // MARK: Lost key-up recovery
    //
    // The tap can miss a release: it is disabled by timeout, Secure Event
    // Input switches on mid-hold, the Mac sleeps, another tap swallows it.
    // Without a fix the chord stays "down" forever — recording never stops
    // (hold mode) or the next tap is ignored as a duplicate (toggle mode).
    // So while any tracked key is believed down, the real keyboard state is
    // polled and a release the tap never saw is synthesized through the same
    // path as a real one.

    /// How often the hardware state is checked while a key is believed down.
    static let hardwarePollInterval: TimeInterval = 0.25
    private var pollTimer: Timer?
    /// The hardware query reported the key held at least once during this
    /// press. Only then is a "not held" reading trusted, so an API that never
    /// reports the key (unusual hardware/remapping) leaves the poller inert
    /// instead of cutting every dictation short.
    private var modifierSeenHeld = false
    private var triggerKeySeenHeld = false

    /// Called on the main thread when the chord completes (start dictation).
    var onTriggerDown: (() -> Void)?
    /// Called on the main thread when the chord breaks (stop dictation).
    var onTriggerUp: (() -> Void)?
    /// Modifier-alone triggers: the key went down and a hold may follow, so
    /// the microphone can start now instead of after `holdDelay`.
    var onArm: (() -> Void)?
    /// The press turned out to be a tap (or the modifier's normal job, like
    /// Fn+Delete): whatever `onArm` started should be dropped.
    var onDisarm: (() -> Void)?

    var isInstalled: Bool { tap != nil }

    // MARK: - Install / remove

    /// Installs the global event tap. Returns false (and logs) when the system
    /// denies creation — usually missing Input Monitoring access.
    func install() -> Bool {
        if tap != nil { return true }

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { proxy, type, event, refcon in
                HotkeyManager.tapCallback(proxy: proxy, type: type, event: event, refcon: refcon)
            },
            userInfo: context
        ) else {
            Log.hotkey.error("CGEvent.tapCreate failed — Input Monitoring access likely missing")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        tap = port
        runLoopSource = source
        Log.hotkey.info("Hotkey tap installed (\(self.trigger.displayName, privacy: .public))")
        return true
    }

    func uninstall() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
        }
        tap = nil
        runLoopSource = nil
        resetChordState()
    }

    /// Re-enables a tap the system disabled (timeout/user-input backpressure).
    private func reenableTap() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.hotkey.info("Event tap re-enabled")
        // Events that arrived while the tap was off are gone: a release among
        // them would otherwise leave the chord stuck down.
        reconcileWithHardware()
    }

    // MARK: - Callback plumbing

    private static func tapCallback(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent,
        refcon: UnsafeMutableRawPointer?
    ) -> Unmanaged<CGEvent>? {
        // The tap source lives on the main run loop, so we are on the main
        // thread here and can hop onto MainActor without suspension.
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            Log.hotkey.warning("Event tap disabled (type \(type.rawValue)); re-enabling")
            MainActor.assumeIsolated {
                manager.reenableTap()
            }
            return Unmanaged.passUnretained(event)
        default:
            break
        }

        let consume = MainActor.assumeIsolated {
            manager.handle(event: event, type: type)
        }

        // Swallow only the chord's own Y; everything else passes through.
        return consume ? nil : Unmanaged.passUnretained(event)
    }

    // MARK: - Edge detection

    /// Returns true when the event is part of the chord and must be swallowed
    /// so it never reaches the focused application.
    private func handle(event: CGEvent, type: CGEventType) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        switch type {
        case .flagsChanged:
            guard let modifierNowDown = trigger.modifierState(keyCode: Int(keyCode), flags: event.flags)
            else { return false }
            guard modifierNowDown != isModifierDown else { return false } // ignore duplicate events
            isModifierDown = modifierNowDown
            evaluate()
            // Never swallow the modifier itself — the system needs it for
            // everything else the user does with that key.
            return false

        case .keyDown:
            // Fn+Delete, Fn+arrows…: the modifier is doing its normal job, so
            // a pending hold is not a dictation.
            // The Globe key also sends its own key events (code 179) on some
            // keyboards; those are the modifier itself, not another key.
            if trigger.triggerKeyCode == nil, keyCode != Self.globeKeyCode { cancelHold() }
            guard let triggerKeyCode = trigger.triggerKeyCode, keyCode == triggerKeyCode else { return false }
            // Only treat the letter as part of the chord when the modifier is
            // in play. Typing that letter normally passes through untouched.
            guard isModifierDown || trigger.modifierHeld(flags: event.flags) else { return false }
            guard !isTriggerKeyDown else { return true } // key-repeat: swallow too
            isTriggerKeyDown = true
            evaluate()
            return true

        case .keyUp:
            guard let triggerKeyCode = trigger.triggerKeyCode, keyCode == triggerKeyCode else { return false }
            guard isTriggerKeyDown else { return false }
            isTriggerKeyDown = false
            evaluate()
            // The matching keyDown was swallowed, so swallow the keyUp as well.
            return true

        default:
            return false
        }
    }

    /// Recomputes chord state and fires edge callbacks exactly once per transition.
    private func evaluate() {
        let chordDown = trigger.triggerKeyCode == nil ? isModifierDown : (isModifierDown && isTriggerKeyDown)

        // A modifier alone arms a timer instead of firing: released before it
        // elapses, the press was a tap and nothing fires at all.
        if trigger.triggerKeyCode == nil, chordDown, !isActive {
            guard holdTimer == nil else { return }
            let timer = Timer(timeInterval: Self.holdDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A key-up lost inside the hold window would otherwise turn
                    // a tap into a recording. If the hardware says released,
                    // this resolves it as a tap (cancelHold → onDisarm).
                    self.reconcileWithHardware()
                    guard self.holdTimer != nil else { return }
                    self.holdTimer = nil
                    if self.isModifierDown { self.setActive(true) } else { self.onDisarm?() }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            holdTimer = timer
            onArm?()
            return
        }

        cancelHold()
        setActive(chordDown)
    }

    private func cancelHold() {
        guard let timer = holdTimer else { return }
        timer.invalidate()
        holdTimer = nil
        onDisarm?()
    }

    private func setActive(_ nowActive: Bool) {
        guard nowActive != isActive else { return }
        isActive = nowActive

        if nowActive {
            Log.hotkey.info("Trigger DOWN (\(self.trigger.displayName, privacy: .public))")
            onTriggerDown?()
        } else {
            Log.hotkey.info("Trigger UP")
            onTriggerUp?()
        }
    }

    /// Forces the chord open in case a keyUp was lost (e.g. focus change mid-hold).
    /// Called defensively when a dictation session ends. Silent: no
    /// `onTriggerUp`. Clearing every flag also stops the poller, so it cannot
    /// fire a second, late UP for the same press.
    func resetChordState() {
        cancelHold()
        isModifierDown = false
        isTriggerKeyDown = false
        isActive = false
    }

    // MARK: - Hardware poller

    /// Runs the poller exactly while some key is believed down or a hold is
    /// pending; stops it otherwise. Idempotent.
    private func updatePolling() {
        keysHeld = trigger.triggerKeyCode == nil ? isModifierDown : (isModifierDown && isTriggerKeyDown)
        let needed = isModifierDown || isTriggerKeyDown || isActive || holdTimer != nil
        if needed, pollTimer == nil {
            let timer = Timer(timeInterval: Self.hardwarePollInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconcileWithHardware() }
            }
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        } else if !needed, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    /// Compares what the tap believes with what the keyboard reports, and
    /// replays any release the tap missed through `evaluate()` — the same
    /// path as a real key-up, so a recording is transcribed, not dropped, and
    /// a pending hold ends in `onDisarm`. `setActive`/`cancelHold` guard their
    /// own edges, so a real key-up arriving later is a no-op (the flag is
    /// already false and `handle` ignores it as a duplicate).
    private func reconcileWithHardware() {
        var released = false
        if isModifierDown {
            if Self.hardwareModifierHeld(trigger) {
                modifierSeenHeld = true
            } else if modifierSeenHeld {
                Log.hotkey.warning("Modifier release missed by the event tap — synthesizing it")
                isModifierDown = false
                released = true
            }
        }
        if isTriggerKeyDown, let code = trigger.triggerKeyCode {
            if Self.hardwareKeyHeld(code) {
                triggerKeySeenHeld = true
            } else if triggerKeySeenHeld {
                Log.hotkey.warning("Trigger key release missed by the event tap — synthesizing it")
                isTriggerKeyDown = false
                released = true
            }
        }
        if released { evaluate() }
    }

    /// The two state tables a key can show up in: the session's combined view
    /// and the raw HID one (upstream of every tap, so it still sees the chord
    /// letter we swallow). Held in either counts as held — a false "held"
    /// only delays recovery, a false "released" would cut a dictation short.
    private static let stateSources: [CGEventSourceStateID] = [.combinedSessionState, .hidSystemState]

    private static func hardwareModifierHeld(_ trigger: Trigger) -> Bool {
        let modifier = Trigger.modifier(trigger.modifierKeyCode)
        return stateSources.contains { source in
            let flags = CGEventSource.flagsState(source)
            let flagHeld = modifier.sideBit.map { flags.rawValue & $0 != 0 } ?? flags.contains(modifier.flag)
            return flagHeld || modifier.keyCodes.contains { CGEventSource.keyState(source, key: CGKeyCode($0)) }
        }
    }

    private static func hardwareKeyHeld(_ keyCode: Int) -> Bool {
        stateSources.contains { CGEventSource.keyState($0, key: CGKeyCode(keyCode)) }
    }
}

// MARK: - Second shortcut: paste last dictation

/// A global shortcut that fires once per press, independent of the
/// push-to-talk trigger: ⌃⌥V, "paste the last dictation again".
///
/// Registered with Carbon's `RegisterEventHotKey` rather than the event tap
/// above, on purpose: it needs no permission, never auto-repeats, the system
/// swallows the keystroke for us, and it cannot disturb the Fn state machine
/// or its poller. ⌃⌥V is free in the common apps (⌥⌘V and ⇧⌥⌘V are the
/// usual "paste and match style" bindings).
@MainActor
final class GlobalShortcut {
    struct Combo {
        /// Resolved per keyboard layout at registration, like ⌘V itself.
        let keyCode: @MainActor () -> UInt32
        let carbonModifiers: UInt32
        /// For menus and Settings, e.g. "⌃⌥V".
        let symbol: String
        /// The same combo as an NSMenuItem key equivalent.
        let keyEquivalent: String
        let modifierMask: NSEvent.ModifierFlags

        /// ponytail: the key is fixed. Make it a setting if it ever collides.
        static let pasteLast = Combo(
            keyCode: { UInt32(PasteKeyResolver.keyCodeForV()) },
            carbonModifiers: UInt32(controlKey | optionKey),
            symbol: "\u{2303}\u{2325}V",
            keyEquivalent: "v",
            modifierMask: [.control, .option]
        )
    }

    private let combo: Combo
    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    /// Tells our hot key apart from any other one this process registers.
    private let hotKeyID = EventHotKeyID(signature: 0x55466C77 /* 'UFlw' */, id: 1)

    init(_ combo: Combo, action: @escaping () -> Void) {
        self.combo = combo
        self.action = action
    }

    /// Returns false (and logs) when another app already owns the combo.
    /// Safe to call repeatedly. The key code is read from the layout active
    /// now; a layout switched later keeps the old position until relaunch.
    @discardableResult
    func register() -> Bool {
        guard hotKey == nil else { return true }

        if handler == nil {
            var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let context = Unmanaged.passUnretained(self).toOpaque()
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                let read = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard read == noErr else { return OSStatus(eventNotHandledErr) }
                // Carbon dispatches application events on the main thread.
                return MainActor.assumeIsolated {
                    let shortcut = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
                    guard id.signature == shortcut.hotKeyID.signature, id.id == shortcut.hotKeyID.id else {
                        return OSStatus(eventNotHandledErr)
                    }
                    Log.hotkey.info("Shortcut \(shortcut.combo.symbol, privacy: .public) pressed")
                    shortcut.action()
                    return noErr
                }
            }, 1, &pressed, context, &handler)
            guard status == noErr else {
                Log.hotkey.error("Shortcut handler install failed (\(status, privacy: .public))")
                return false
            }
        }

        let status = RegisterEventHotKey(
            combo.keyCode(), combo.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKey)
        guard status == noErr else {
            hotKey = nil
            Log.hotkey.error("Shortcut \(self.combo.symbol, privacy: .public) unavailable (\(status, privacy: .public)) — another app may own it")
            return false
        }
        Log.hotkey.info("Shortcut \(self.combo.symbol, privacy: .public) registered")
        return true
    }
}


#if DEBUG
// MARK: - Self-test (`--hotkey-selftest`)

/// Feeds synthetic key events through the real state machine and checks the
/// edges it fires. No event tap and no permission needed.
extension HotkeyManager {
    static func selfTest() async -> Bool {
        var failures: [String] = []
        let manager = HotkeyManager()
        var log: [String] = []
        manager.onTriggerDown = { log.append("down") }
        manager.onTriggerUp = { log.append("up") }
        manager.onArm = { log.append("arm") }
        manager.onDisarm = { log.append("disarm") }

        func flags(_ code: Int, down: Bool, raw: UInt64) {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: down ? raw : 0x100)
            _ = manager.handle(event: event, type: .flagsChanged)
        }
        @discardableResult
        func key(_ code: Int, down: Bool, raw: UInt64 = 0x100) -> Bool {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
            event.flags = CGEventFlags(rawValue: raw)
            return manager.handle(event: event, type: down ? .keyDown : .keyUp)
        }
        func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func expect(_ name: String, _ want: [String]) {
            if log != want { failures.append("\(name): got \(log), want \(want)") }
            log.removeAll()
            manager.resetChordState()
            log.removeAll()
        }
        let alt = CGEventFlags.maskAlternate.rawValue, cmd = CGEventFlags.maskCommand.rawValue
        let fn = CGEventFlags.maskSecondaryFn.rawValue, shift = CGEventFlags.maskShift.rawValue

        // Right Option held alone: arms, fires after the hold delay, stops on release.
        manager.setTrigger(.init(modifierKeyCode: kVK_RightOption, triggerKeyCode: nil))
        flags(kVK_RightOption, down: true, raw: alt | 0x40); await wait(400)
        flags(kVK_RightOption, down: false, raw: 0)
        expect("right option hold", ["arm", "down", "up"])

        // Left Option must not trigger a Right Option hotkey.
        flags(kVK_Option, down: true, raw: alt | 0x20); await wait(400)
        flags(kVK_Option, down: false, raw: 0)
        expect("left option ignored", [])

        // Plain "Option" answers to the right-hand key too (was left only).
        manager.setTrigger(.init(modifierKeyCode: kVK_Option, triggerKeyCode: nil))
        flags(kVK_RightOption, down: true, raw: alt | 0x40); await wait(400)
        flags(kVK_RightOption, down: false, raw: 0)
        expect("either option", ["arm", "down", "up"])

        // A quick tap is not a dictation.
        flags(kVK_Option, down: true, raw: alt | 0x20); await wait(100)
        flags(kVK_Option, down: false, raw: 0); await wait(300)
        expect("tap", ["arm", "disarm"])

        // Fn hold survives the Globe key's own key-down (code 179).
        manager.setTrigger(.init(modifierKeyCode: kVK_Function, triggerKeyCode: nil))
        flags(kVK_Function, down: true, raw: fn)
        key(Int(globeKeyCode), down: true, raw: fn); await wait(400)
        flags(kVK_Function, down: false, raw: 0)
        expect("fn + globe event", ["arm", "down", "up"])

        // Fn + Delete is Fn's own job: no dictation.
        flags(kVK_Function, down: true, raw: fn)
        key(kVK_Delete, down: true, raw: fn); await wait(400)
        flags(kVK_Function, down: false, raw: 0)
        expect("fn + delete", ["arm", "disarm"])

        // Right Command + Space chord: fires at once, Space swallowed, stops on release.
        manager.setTrigger(.init(modifierKeyCode: kVK_RightCommand, triggerKeyCode: kVK_Space))
        flags(kVK_RightCommand, down: true, raw: cmd | 0x10)
        let swallowed = key(kVK_Space, down: true, raw: cmd | 0x10)
        key(kVK_Space, down: false, raw: cmd | 0x10)
        flags(kVK_RightCommand, down: false, raw: 0)
        if !swallowed { failures.append("chord key not swallowed") }
        expect("right command + space", ["down", "up"])

        // Left Command + Space (Spotlight) is left alone.
        flags(kVK_Command, down: true, raw: cmd | 0x08)
        let passed = !key(kVK_Space, down: true, raw: cmd | 0x08)
        key(kVK_Space, down: false, raw: cmd | 0x08)
        flags(kVK_Command, down: false, raw: 0)
        if !passed { failures.append("left command + space was swallowed") }
        expect("spotlight untouched", [])

        // Control + F5 chord.
        manager.setTrigger(.init(modifierKeyCode: kVK_Control, triggerKeyCode: kVK_F5))
        flags(kVK_RightControl, down: true, raw: CGEventFlags.maskControl.rawValue | 0x2000)
        key(kVK_F5, down: true, raw: CGEventFlags.maskControl.rawValue)
        key(kVK_F5, down: false, raw: CGEventFlags.maskControl.rawValue)
        expect("control + f5", ["down", "up"])

        // Shift alone: typing a capital letter is not a dictation.
        manager.setTrigger(.init(modifierKeyCode: kVK_Shift, triggerKeyCode: nil))
        flags(kVK_Shift, down: true, raw: shift | 0x02)
        key(kVK_ANSI_A, down: true, raw: shift); await wait(400)
        flags(kVK_Shift, down: false, raw: 0)
        expect("shift + letter", ["arm", "disarm"])
        if Trigger.chordKeys(for: kVK_Shift).contains(where: { $0.code == kVK_ANSI_A }) {
            failures.append("Shift + letter offered as a chord")
        }

        if CGEventFlags(rawValue: 0x40).contains(.maskAlternate) { failures.append("side bit overlaps flag") }
        for failure in failures { print("HOTKEY FAIL: \(failure)") }
        print(failures.isEmpty ? "HOTKEY SELFTEST OK" : "HOTKEY SELFTEST: \(failures.count) failed")
        return failures.isEmpty
    }
}
#endif
