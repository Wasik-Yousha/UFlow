import AppKit
import Carbon.HIToolbox
import CoreGraphics
import IOKit

/// Global push-to-talk trigger manager.
///
/// The hotkey is whatever the user records in Settings: one or more modifier
/// keys (Fn, Control, Option, Shift, Command; a right-hand key means that side
/// only), optionally plus one more key. Default: hold **Fn/Globe** alone.
///
/// - Modifiers alone fire after `holdDelay`, so a quick tap stays the system's
///   (Fn → emoji picker) and typing a shortcut cancels the pending hold.
/// - With a key, the chord fires at once and that key is swallowed so it
///   never types into the focused app. Everything else passes through.
/// - Recording runs through this same event tap, so a combination that could
///   be recorded is, by construction, one the tap can see.
/// - When Secure Event Input is active, macOS stops delivering key events to
///   taps; the manager simply goes quiet around password fields.
@MainActor
final class HotkeyManager {
    /// The push-to-talk combination. Set from Settings.
    struct Trigger: Equatable, Codable {
        /// Modifier key codes that must be held. A left-hand code (or Fn)
        /// accepts either side; a right-hand code requires that side.
        var modifiers: [Int] = [kVK_Function]
        /// The key that completes the chord; nil means the modifiers alone.
        var key: Int?

        static let `default` = Trigger()

        // MARK: Modifier keys

        struct ModifierKey {
            let code: Int
            let name: String
            let flag: CGEventFlags
            /// Device-dependent bit (IOLLEvent.h `NX_DEVICE*KEYMASK`) for this
            /// physical key.
            let deviceBit: UInt64
            /// Right-hand keys require their own side; left-hand ones and Fn
            /// accept either side.
            let rightSide: Bool
            /// Sort order in the shortcut's name: Fn, Control, Option, Shift, Command.
            let order: Int
        }

        static let modifierTable: [ModifierKey] = [
            ModifierKey(code: kVK_Function, name: "Fn", flag: .maskSecondaryFn, deviceBit: 0, rightSide: false, order: 0),
            ModifierKey(code: kVK_Control, name: "Control", flag: .maskControl, deviceBit: 0x01, rightSide: false, order: 1),
            ModifierKey(code: kVK_RightControl, name: "Right Control", flag: .maskControl, deviceBit: 0x2000, rightSide: true, order: 1),
            ModifierKey(code: kVK_Option, name: "Option", flag: .maskAlternate, deviceBit: 0x20, rightSide: false, order: 2),
            ModifierKey(code: kVK_RightOption, name: "Right Option", flag: .maskAlternate, deviceBit: 0x40, rightSide: true, order: 2),
            ModifierKey(code: kVK_Shift, name: "Shift", flag: .maskShift, deviceBit: 0x02, rightSide: false, order: 3),
            ModifierKey(code: kVK_RightShift, name: "Right Shift", flag: .maskShift, deviceBit: 0x04, rightSide: true, order: 3),
            ModifierKey(code: kVK_Command, name: "Command", flag: .maskCommand, deviceBit: 0x08, rightSide: false, order: 4),
            ModifierKey(code: kVK_RightCommand, name: "Right Command", flag: .maskCommand, deviceBit: 0x10, rightSide: true, order: 4),
        ]

        static func modifierKey(_ code: Int) -> ModifierKey? {
            modifierTable.first { $0.code == code }
        }

        /// Is this one modifier held, judging by an event's flags?
        static func isHeld(_ modifier: ModifierKey, flags: CGEventFlags) -> Bool {
            modifier.rightSide ? flags.rawValue & modifier.deviceBit != 0 : flags.contains(modifier.flag)
        }

        /// Are all of this trigger's modifiers held, judging by an event's flags?
        func modifiersHeld(flags: CGEventFlags) -> Bool {
            !modifiers.isEmpty && modifiers.allSatisfy { code in
                Self.modifierKey(code).map { Self.isHeld($0, flags: flags) } ?? false
            }
        }

        // MARK: Names

        var displayName: String {
            let mods = modifiers.compactMap(Self.modifierKey).sorted { $0.order < $1.order }.map(\.name)
            return (mods + [key.map(Self.keyName)].compactMap { $0 }).joined(separator: " + ")
        }

        /// The name printed on the keys of the keyboard in use: "Windows +
        /// Space" on a PC keyboard, after any Control/Command swap in System
        /// Settings. Same as `displayName` on an Apple keyboard.
        var keyCapName: String {
            guard let caps = KeyCaps.current() else { return displayName }
            // In the order Windows writes them: Ctrl, Windows, Alt, Shift.
            func rank(_ cap: String) -> Int {
                ["Fn", "Ctrl", "Windows", "Alt", "Shift"].firstIndex { cap.hasSuffix($0) } ?? 9
            }
            let mods = modifiers.compactMap(Self.modifierKey)
                .map { caps.names[$0.code] ?? $0.name }
                .sorted { rank($0) < rank($1) }
            return (mods + [key.map(Self.keyName)].compactMap { $0 }).joined(separator: " + ")
        }

        /// For menus: the key-cap name, with the Mac name after it when they differ.
        var menuName: String {
            let caps = keyCapName
            return caps == displayName ? caps : "\(caps)  (\(displayName))"
        }

        private static let specialKeyNames: [Int: String] = [
            kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
            kVK_ForwardDelete: "Forward Delete", kVK_Escape: "Escape", kVK_Help: "Help",
            kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down",
            kVK_LeftArrow: "Left Arrow", kVK_RightArrow: "Right Arrow",
            kVK_UpArrow: "Up Arrow", kVK_DownArrow: "Down Arrow", kVK_ANSI_KeypadEnter: "Enter",
        ]

        private static let functionKeys: [Int: String] = [
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
            kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
            kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
        ]

        static func isFunctionKey(_ code: Int) -> Bool { functionKeys[code] != nil }

        /// The key's name on the current keyboard layout ("Y", "Space", "F5").
        static func keyName(_ code: Int) -> String {
            if let name = functionKeys[code] ?? specialKeyNames[code] { return name }
            if let typed = typedCharacter(code), !typed.isEmpty { return typed.uppercased() }
            return "Key \(code)"
        }

        /// What the key types on the current layout, without modifiers.
        private static func typedCharacter(_ code: Int) -> String? {
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(data) else { return nil }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKeys: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeys, chars.count, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let text = String(utf16CodeUnits: chars, count: length)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }

        // MARK: Settings menus

        /// What Settings → Hold offers. Anything else can be recorded.
        static let holdChoices: [[Int]] = [
            [kVK_Function],
            [kVK_RightOption], [kVK_RightCommand], [kVK_RightControl], [kVK_RightShift],
            [kVK_Control], [kVK_Option], [kVK_Command], [kVK_Shift],
            [kVK_Control, kVK_Option], [kVK_Control, kVK_Command], [kVK_Option, kVK_Command],
            [kVK_Control, kVK_Shift], [kVK_Option, kVK_Shift], [kVK_Command, kVK_Shift],
            [kVK_Function, kVK_Control], [kVK_Function, kVK_Option],
            [kVK_Function, kVK_Command], [kVK_Function, kVK_Shift],
            [], // an F key on its own
        ]

        /// What Settings → And press offers, in keyboard-ish order.
        static let keyChoices: [Int] = [kVK_Space, kVK_Return, kVK_Tab, kVK_Escape]
            + [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
               kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
               kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
               kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
            + [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
               kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]
            + [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
               kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
            + [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]

        /// Same set of keys, any order: [Control, Option] == [Option, Control].
        static func sameModifiers(_ a: [Int], _ b: [Int]) -> Bool { Set(a) == Set(b) }

        /// The name a Hold choice shows.
        static func holdName(_ modifiers: [Int]) -> String {
            modifiers.isEmpty ? "Nothing (F key alone)" : Trigger(modifiers: modifiers).menuName
        }

        /// Why this combination can't be a hotkey, or nil when it can.
        var problem: String? {
            if modifiers.isEmpty {
                guard let key else { return "Press a key." }
                return Self.isFunctionKey(key) ? nil : "A key on its own would stop it from typing. Hold Fn, Control, Option or Command with it, or use an F key."
            }
            if let key, !Self.isFunctionKey(key), key != kVK_Space,
               modifiers.allSatisfy({ Self.modifierKey($0)?.flag == .maskShift }) {
                return "Shift with that key types a capital. Add Fn, Control, Option or Command."
            }
            return nil
        }
    }

    enum RecordResult {
        case recorded(Trigger)
        case rejected(String)
        case cancelled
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
            // A fresh press: the poller must see the keys held again before it
            // may conclude they were released (see `reconcileWithHardware`).
            if isModifierDown, !oldValue { modifierSeenHeld = Self.hardwareModifiersHeld(trigger) }
            updatePolling()
        }
    }
    private var isTriggerKeyDown = false {
        didSet {
            if isTriggerKeyDown, !oldValue, let code = trigger.key {
                triggerKeySeenHeld = Self.hardwareKeyHeld(code)
            }
            updatePolling()
        }
    }
    private var isActive = false { didSet { updatePolling() } }

    /// How long modifiers alone must be held before dictation starts. Shorter
    /// than this is a tap and belongs to the system (Fn → emoji picker).
    /// ponytail: fixed delay — the calibration knob if taps start dictating
    /// (raise it) or holds feel sluggish (lower it).
    static let holdDelay: TimeInterval = 0.3

    /// Key code some Apple keyboards send for the Globe key alongside the
    /// usual Fn flag change.
    static let globeKeyCode: Int64 = 179

    private var holdTimer: Timer? { didSet { updatePolling() } }

    // MARK: Recording a new hotkey

    private var recordCompletion: ((RecordResult) -> Void)?
    /// Every modifier pressed during this attempt, and those still down.
    private var recordPressed: [Int] = []
    private var recordHeld: Set<Int> = []
    /// The key that ended a recording: its key-up must be swallowed too.
    private var swallowKeyUp: Int64?

    var isRecording: Bool { recordCompletion != nil }

    /// Listens for the next combination instead of dictating. Ends when a key
    /// is pressed with the modifiers held, when held modifiers are all let go,
    /// or on Escape (cancelled).
    func startRecording(_ completion: @escaping (RecordResult) -> Void) {
        resetChordState()
        recordPressed = []
        recordHeld = []
        recordCompletion = completion
    }

    func cancelRecording() { finishRecording(.cancelled) }

    private func finishRecording(_ result: RecordResult) {
        guard let completion = recordCompletion else { return }
        recordCompletion = nil
        recordPressed = []
        recordHeld = []
        completion(result)
    }

    private func recorded(_ candidate: Trigger) {
        if let problem = candidate.problem {
            finishRecording(.rejected(problem))
        } else {
            finishRecording(.recorded(candidate))
        }
    }

    /// Returns true to swallow the event.
    private func handleRecording(event: CGEvent, type: CGEventType, keyCode: Int64) -> Bool {
        switch type {
        case .flagsChanged:
            guard let modifier = Trigger.modifierKey(Int(keyCode)) else { return false }
            let down = modifier.code == kVK_Function
                ? event.flags.contains(.maskSecondaryFn)
                : event.flags.rawValue & modifier.deviceBit != 0
            if down {
                recordHeld.insert(modifier.code)
                if !recordPressed.contains(modifier.code) { recordPressed.append(modifier.code) }
            } else {
                recordHeld.remove(modifier.code)
                if recordHeld.isEmpty, !recordPressed.isEmpty {
                    recorded(Trigger(modifiers: recordPressed, key: nil))
                }
            }
            return false
        case .keyDown:
            guard keyCode != Self.globeKeyCode else { return false }
            if keyCode == kVK_Escape, recordHeld.isEmpty {
                finishRecording(.cancelled)
            } else {
                swallowKeyUp = keyCode
                let held = recordPressed.filter { recordHeld.contains($0) }
                recorded(Trigger(modifiers: held, key: Int(keyCode)))
            }
            return true
        default:
            return false
        }
    }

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
    /// The hardware query reported the keys held at least once during this
    /// press. Only then is a "not held" reading trusted, so an API that never
    /// reports the key (unusual hardware/remapping) leaves the poller inert
    /// instead of cutting every dictation short.
    private var modifierSeenHeld = false
    private var triggerKeySeenHeld = false

    /// Called on the main thread when the chord completes (start dictation).
    var onTriggerDown: (() -> Void)?
    /// Called on the main thread when the chord breaks (stop dictation).
    var onTriggerUp: (() -> Void)?
    /// Modifier-only triggers: the keys went down and a hold may follow, so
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

        // Swallow only the chord's own key; everything else passes through.
        return consume ? nil : Unmanaged.passUnretained(event)
    }

    // MARK: - Edge detection

    /// Returns true when the event is part of the chord and must be swallowed
    /// so it never reaches the focused application.
    private func handle(event: CGEvent, type: CGEventType) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyUp, let pending = swallowKeyUp, pending == keyCode {
            swallowKeyUp = nil
            return true
        }
        if isRecording { return handleRecording(event: event, type: type, keyCode: keyCode) }

        switch type {
        case .flagsChanged:
            guard !trigger.modifiers.isEmpty else { return false }
            let held = trigger.modifiersHeld(flags: event.flags)
            guard held != isModifierDown else { return false } // ignore duplicate events
            isModifierDown = held
            evaluate()
            // Never swallow modifiers — the system needs them for everything
            // else the user does with those keys.
            return false

        case .keyDown:
            guard keyCode != Self.globeKeyCode else { return false } // the Globe key itself
            // Fn+Delete, ⌥+letter…: the modifiers are doing their normal job,
            // so a pending hold is not a dictation.
            if trigger.key == nil { cancelHold() }
            guard let key = trigger.key, keyCode == key else { return false }
            // Only treat the key as part of the chord when the modifiers are
            // in play. Typing that key normally passes through untouched.
            guard trigger.modifiers.isEmpty || isModifierDown || trigger.modifiersHeld(flags: event.flags)
            else { return false }
            guard !isTriggerKeyDown else { return true } // key-repeat: swallow too
            if !trigger.modifiers.isEmpty, !isModifierDown { isModifierDown = true }
            isTriggerKeyDown = true
            evaluate()
            return true

        case .keyUp:
            guard let key = trigger.key, keyCode == key else { return false }
            guard isTriggerKeyDown else { return false }
            isTriggerKeyDown = false
            evaluate()
            // The matching keyDown was swallowed, so swallow the keyUp as well.
            return true

        default:
            return false
        }
    }

    /// Is the whole chord down right now?
    private var chordDown: Bool {
        guard trigger.key != nil else { return isModifierDown }
        return isTriggerKeyDown && (trigger.modifiers.isEmpty || isModifierDown)
    }

    /// Recomputes chord state and fires edge callbacks exactly once per transition.
    private func evaluate() {
        let down = chordDown

        // Modifiers alone arm a timer instead of firing: released before it
        // elapses, the press was a tap and nothing fires at all.
        if trigger.key == nil, down, !isActive {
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
        setActive(down)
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
    /// own edges, so a real key-up arriving later is a no-op.
    private func reconcileWithHardware() {
        var released = false
        if isModifierDown {
            if Self.hardwareModifiersHeld(trigger) {
                modifierSeenHeld = true
            } else if modifierSeenHeld {
                Log.hotkey.warning("Modifier release missed by the event tap — synthesizing it")
                isModifierDown = false
                released = true
            }
        }
        if isTriggerKeyDown, let code = trigger.key {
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
    /// key we swallow). Held in either counts as held — a false "held" only
    /// delays recovery, a false "released" would cut a dictation short.
    private static let stateSources: [CGEventSourceStateID] = [.combinedSessionState, .hidSystemState]

    /// Side-blind on purpose: the state tables don't reliably carry the
    /// left/right bits, and a false "held" only delays recovery.
    private static func hardwareModifiersHeld(_ trigger: Trigger) -> Bool {
        trigger.modifiers.compactMap(Trigger.modifierKey).allSatisfy { modifier in
            let codes = Trigger.modifierTable.filter { $0.flag == modifier.flag }.map(\.code)
            return stateSources.contains { source in
                CGEventSource.flagsState(source).contains(modifier.flag)
                    || codes.contains { CGEventSource.keyState(source, key: CGKeyCode($0)) }
            }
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

    private var combo: Combo
    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    /// Tells our hot key apart from any other one this process registers.
    private let hotKeyID: EventHotKeyID

    /// `id`: unique per shortcut in this process (1 is paste-last).
    init(_ combo: Combo, id: UInt32 = 1, action: @escaping () -> Void) {
        self.combo = combo
        self.action = action
        hotKeyID = EventHotKeyID(signature: 0x55466C77 /* 'UFlw' */, id: id)
    }

    /// Switches to another key combination, or none.
    @discardableResult
    func change(to newCombo: Combo?) -> Bool {
        unregister()
        guard let newCombo else { return true }
        combo = newCombo
        return register()
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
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

        let ctrl = CGEventFlags.maskControl.rawValue, alt = CGEventFlags.maskAlternate.rawValue
        let cmd = CGEventFlags.maskCommand.rawValue, shift = CGEventFlags.maskShift.rawValue
        let fn = CGEventFlags.maskSecondaryFn.rawValue

        @discardableResult
        func flags(_ code: Int, _ raw: UInt64) -> Bool {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: raw | 0x100)
            return manager.handle(event: event, type: .flagsChanged)
        }
        @discardableResult
        func key(_ code: Int, down: Bool, _ raw: UInt64 = 0) -> Bool {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
            event.flags = CGEventFlags(rawValue: raw | 0x100)
            return manager.handle(event: event, type: down ? .keyDown : .keyUp)
        }
        func wait(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        func expect(_ name: String, _ want: [String]) {
            if log != want { failures.append("\(name): got \(log), want \(want)") }
            manager.resetChordState()
            log.removeAll()
        }
        func use(_ trigger: Trigger) { manager.setTrigger(trigger) }

        // Fn alone: hold fires after the delay, release stops.
        use(.default)
        flags(kVK_Function, fn); await wait(400); flags(kVK_Function, 0)
        expect("fn hold", ["arm", "down", "up"])
        // Quick tap: nothing.
        flags(kVK_Function, fn); await wait(100); flags(kVK_Function, 0); await wait(300)
        expect("fn tap", ["arm", "disarm"])
        // Globe key's own key event doesn't cancel the hold.
        flags(kVK_Function, fn); key(Int(globeKeyCode), down: true, fn); await wait(400); flags(kVK_Function, 0)
        expect("fn + globe event", ["arm", "down", "up"])
        // Fn + Delete is Fn's own job.
        flags(kVK_Function, fn); key(kVK_Delete, down: true, fn); await wait(400); flags(kVK_Function, 0)
        expect("fn + delete", ["arm", "disarm"])

        // Fn + Space chord, held 1 s: fires at once, Space swallowed, stops on release.
        use(Trigger(modifiers: [kVK_Function], key: kVK_Space))
        flags(kVK_Function, fn)
        if !key(kVK_Space, down: true, fn) { failures.append("fn+space: space not swallowed") }
        key(kVK_Space, down: true, fn) // key repeat
        await wait(1000)
        key(kVK_Space, down: false, fn); flags(kVK_Function, 0)
        expect("fn + space hold", ["down", "up"])
        // Plain Space still types.
        if key(kVK_Space, down: true) { failures.append("plain space swallowed") }
        key(kVK_Space, down: false)
        expect("plain space", [])

        // Control + Option together (two modifiers, no key).
        use(Trigger(modifiers: [kVK_Control, kVK_Option], key: nil))
        flags(kVK_Control, ctrl | 0x01); flags(kVK_Option, ctrl | 0x01 | alt | 0x20); await wait(400)
        flags(kVK_Option, ctrl | 0x01); flags(kVK_Control, 0)
        expect("control + option", ["arm", "down", "up"])
        // Control alone does nothing.
        flags(kVK_Control, ctrl | 0x01); await wait(400); flags(kVK_Control, 0)
        expect("control alone ignored", [])

        // Command + Shift + D.
        use(Trigger(modifiers: [kVK_Command, kVK_Shift], key: kVK_ANSI_D))
        flags(kVK_Command, cmd | 0x08); flags(kVK_Shift, cmd | 0x08 | shift | 0x02)
        key(kVK_ANSI_D, down: true, cmd | shift); await wait(300)
        key(kVK_ANSI_D, down: false, cmd | shift); flags(kVK_Shift, cmd | 0x08); flags(kVK_Command, 0)
        expect("command + shift + d", ["down", "up"])
        // Command + D alone (a different shortcut) passes through.
        flags(kVK_Command, cmd | 0x08)
        if key(kVK_ANSI_D, down: true, cmd) { failures.append("command+d swallowed") }
        key(kVK_ANSI_D, down: false, cmd); flags(kVK_Command, 0)
        expect("command + d untouched", [])

        // Right Option alone; left Option ignored; Option (left) accepts the right key.
        use(Trigger(modifiers: [kVK_RightOption], key: nil))
        flags(kVK_RightOption, alt | 0x40); await wait(400); flags(kVK_RightOption, 0)
        expect("right option", ["arm", "down", "up"])
        flags(kVK_Option, alt | 0x20); await wait(400); flags(kVK_Option, 0)
        expect("left option ignored", [])
        use(Trigger(modifiers: [kVK_Option], key: nil))
        flags(kVK_RightOption, alt | 0x40); await wait(400); flags(kVK_RightOption, 0)
        expect("option either side", ["arm", "down", "up"])

        // F5 on its own.
        use(Trigger(modifiers: [], key: kVK_F5))
        if !key(kVK_F5, down: true) { failures.append("f5 not swallowed") }
        await wait(300); key(kVK_F5, down: false)
        expect("f5 alone", ["down", "up"])

        // Recording: Control + Option + Space.
        var result: RecordResult?
        manager.startRecording { result = $0 }
        flags(kVK_Control, ctrl | 0x01); flags(kVK_Option, ctrl | 0x01 | alt | 0x20)
        let ate = key(kVK_Space, down: true, ctrl | alt)
        let ateUp = key(kVK_Space, down: false, ctrl | alt)
        flags(kVK_Option, ctrl | 0x01); flags(kVK_Control, 0)
        if case .recorded(let t)? = result, t.modifiers == [kVK_Control, kVK_Option], t.key == kVK_Space, ate, ateUp {
            if t.displayName != "Control + Option + Space" { failures.append("name: \(t.displayName)") }
        } else { failures.append("record ⌃⌥Space: \(String(describing: result))") }
        expect("no dictation while recording", [])

        // Recording: Fn alone (press and release).
        result = nil
        manager.startRecording { result = $0 }
        flags(kVK_Function, fn); flags(kVK_Function, 0)
        if case .recorded(let t)? = result, t == .default {} else { failures.append("record fn: \(String(describing: result))") }

        // Recording: Right Command alone.
        result = nil
        manager.startRecording { result = $0 }
        flags(kVK_RightCommand, cmd | 0x10); flags(kVK_RightCommand, 0)
        if case .recorded(let t)? = result, t.modifiers == [kVK_RightCommand], t.key == nil {
            if t.displayName != "Right Command" { failures.append("name: \(t.displayName)") }
        } else { failures.append("record right command: \(String(describing: result))") }

        // Recording: a plain letter is refused; Escape cancels.
        result = nil
        manager.startRecording { result = $0 }
        key(kVK_ANSI_A, down: true); key(kVK_ANSI_A, down: false)
        if case .rejected? = result {} else { failures.append("plain letter accepted") }
        result = nil
        manager.startRecording { result = $0 }
        key(kVK_Escape, down: true); key(kVK_Escape, down: false)
        if case .cancelled? = result {} else { failures.append("escape didn't cancel") }
        // Shift + letter refused.
        result = nil
        manager.startRecording { result = $0 }
        flags(kVK_Shift, shift | 0x02); key(kVK_ANSI_A, down: true, shift); key(kVK_ANSI_A, down: false, shift); flags(kVK_Shift, 0)
        if case .rejected? = result {} else { failures.append("shift+letter accepted") }

        // Old settings migrate.
        if Trigger(modifiers: [kVK_Function], key: kVK_ANSI_Y).displayName != "Fn + Y" {
            failures.append("fn+y name: \(Trigger(modifiers: [kVK_Function], key: kVK_ANSI_Y).displayName)")
        }

        for failure in failures { print("HOTKEY FAIL: \(failure)") }
        print(failures.isEmpty ? "HOTKEY SELFTEST OK" : "HOTKEY SELFTEST: \(failures.count) failed")
        return failures.isEmpty
    }
}
#endif

// MARK: - Key caps

/// What the modifier keys are called on the keyboard in use.
///
/// UFlow sees keys by their Mac role (Control, Option, Command). A PC keyboard
/// labels them Ctrl, Alt and Windows, and Windows users often swap Control and
/// Command in System Settings → Keyboard → Modifier Keys so Ctrl+C still
/// copies. Then the key printed "Right Ctrl" sends Right Command, and a
/// "Right Control" hotkey can never fire. This maps each role back to the key
/// that produces it, so Settings can say "Right Ctrl".
enum KeyCaps {
    struct Info {
        /// The keyboard's name, e.g. "Xiaomi Wireless Keyboard and Mouse Combo 2".
        let keyboard: String
        /// Mac modifier key code → name printed on the PC key that sends it.
        let names: [Int: String]
        /// Control and Command are swapped in System Settings.
        let swapsControlCommand: Bool
    }

    /// HID usage (page 7) of each modifier → (Mac key code, PC key-cap name).
    private static let usages: [(usage: Int, code: Int, cap: String)] = [
        (0xE0, kVK_Control, "Ctrl"), (0xE1, kVK_Shift, "Shift"),
        (0xE2, kVK_Option, "Alt"), (0xE3, kVK_Command, "Windows"),
        (0xE4, kVK_RightControl, "Right Ctrl"), (0xE5, kVK_RightShift, "Right Shift"),
        (0xE6, kVK_RightOption, "Right Alt"), (0xE7, kVK_RightCommand, "Right Windows"),
    ]
    private static let appleVendors: Set<Int> = [0x05AC, 0x004C]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (at: Date, info: Info?)?

    /// Nil when no PC keyboard is connected (Mac names are right as they are).
    /// Rechecked at most every few seconds: menus ask for names often.
    static func current() -> Info? {
        lock.lock()
        defer { lock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < 3 { return cached.info }
        let info = detect()
        cached = (Date(), info)
        return info
    }

    private static func detect() -> Info? {
        guard let keyboard = pcKeyboards().first else { return nil }
        // Src → Dst, by HID usage, for this keyboard.
        var remap: [Int: Int] = [:]
        let key = "com.apple.keyboard.modifiermapping.\(keyboard.vendor)-\(keyboard.product)-0" as CFString
        if let entries = CFPreferencesCopyValue(key, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser,
                                                kCFPreferencesCurrentHost) as? [[String: Any]] {
            for entry in entries {
                guard let src = (entry["HIDKeyboardModifierMappingSrc"] as? NSNumber)?.int64Value,
                      let dst = (entry["HIDKeyboardModifierMappingDst"] as? NSNumber)?.int64Value else { continue }
                remap[Int(src & 0xFF)] = Int(dst & 0xFF)
            }
        }
        var names: [Int: String] = [:]
        for (usage, _, cap) in usages {
            let produced = remap[usage] ?? usage
            guard let role = usages.first(where: { $0.usage == produced }), names[role.code] == nil else { continue }
            names[role.code] = cap
        }
        let swapped = remap[0xE0] == 0xE3 || remap[0xE3] == 0xE0
        return Info(keyboard: keyboard.name, names: names, swapsControlCommand: swapped)
    }

    /// Connected keyboards not made by Apple. Read from the I/O registry,
    /// which needs no permission.
    private static func pcKeyboards() -> [(name: String, vendor: Int, product: Int)] {
        guard let matching = IOServiceMatching("IOHIDDevice") as NSMutableDictionary? else { return [] }
        matching["PrimaryUsagePage"] = 1
        matching["PrimaryUsage"] = 6
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var found: [(String, Int, Int)] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ name: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            let vendor = (property("VendorID") as? NSNumber)?.intValue ?? 0
            let product = (property("ProductID") as? NSNumber)?.intValue ?? 0
            let builtIn = (property("Built-In") as? NSNumber)?.boolValue ?? false
            guard !builtIn, vendor != 0, !appleVendors.contains(vendor),
                  !found.contains(where: { $0.1 == vendor && $0.2 == product }) else { continue }
            found.append((property("Product") as? String ?? "your keyboard", vendor, product))
        }
        return found
    }
}

// MARK: - Language shortcut

/// The global shortcut that steps to the next dictation language.
enum LanguageShortcut: String, CaseIterable {
    case off
    case controlOptionL, controlShiftL, optionShiftL, commandShiftL, controlOptionSpace

    static let `default` = LanguageShortcut.controlOptionL

    /// The Mac modifier keys and the key, as UFlow sees them.
    private var keys: (modifiers: [Int], key: Int)? {
        switch self {
        case .off: nil
        case .controlOptionL: ([kVK_Control, kVK_Option], kVK_ANSI_L)
        case .controlShiftL: ([kVK_Control, kVK_Shift], kVK_ANSI_L)
        case .optionShiftL: ([kVK_Option, kVK_Shift], kVK_ANSI_L)
        case .commandShiftL: ([kVK_Command, kVK_Shift], kVK_ANSI_L)
        case .controlOptionSpace: ([kVK_Control, kVK_Option], kVK_Space)
        }
    }

    var combo: GlobalShortcut.Combo? {
        guard let keys else { return nil }
        var carbon = 0
        var mask: NSEvent.ModifierFlags = []
        var symbol = ""
        for (code, bit, flag, glyph) in [(kVK_Control, controlKey, NSEvent.ModifierFlags.control, "\u{2303}"),
                                         (kVK_Option, optionKey, .option, "\u{2325}"),
                                         (kVK_Shift, shiftKey, .shift, "\u{21E7}"),
                                         (kVK_Command, cmdKey, .command, "\u{2318}")] where keys.modifiers.contains(code) {
            carbon |= bit
            mask.insert(flag)
            symbol += glyph
        }
        let space = keys.key == kVK_Space
        return GlobalShortcut.Combo(keyCode: { UInt32(keys.key) }, carbonModifiers: UInt32(carbon),
                                    symbol: symbol + (space ? "Space" : "L"),
                                    keyEquivalent: space ? " " : "l", modifierMask: mask)
    }

    /// As printed on the keyboard in use: "Windows + Alt + L" on a PC
    /// keyboard with Control and Command swapped, "Control + Option + L" on a Mac's.
    var name: String {
        guard let keys else { return "Off" }
        return HotkeyManager.Trigger(modifiers: keys.modifiers, key: keys.key).keyCapName
    }

    /// Shares keys with the dictation hotkey, so pressing it starts a
    /// dictation first (which the switch then drops).
    func overlaps(_ hotkey: HotkeyManager.Trigger) -> Bool {
        guard let keys, hotkey.key == nil else { return false }
        let flags = Set(keys.modifiers.compactMap { HotkeyManager.Trigger.modifierKey($0)?.flag.rawValue })
        let held = Set(hotkey.modifiers.compactMap { HotkeyManager.Trigger.modifierKey($0)?.flag.rawValue })
        return !held.isEmpty && held.isSubset(of: flags)
    }

    /// Why a choice may not work; nil when there's nothing to say.
    var caution: String? {
        switch self {
        case .controlOptionSpace:
            "macOS uses this to switch keyboard input source. Turn that off in System Settings → Keyboard → Keyboard Shortcuts → Input Sources, or pick another."
        case .commandShiftL:
            "Some apps use this themselves (VS Code: select all matches); UFlow takes it over everywhere."
        default: nil
        }
    }
}
