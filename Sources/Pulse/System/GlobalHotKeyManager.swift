import Carbon.HIToolbox
import Foundation

/// Global keyboard shortcut presets for toggling the Pulse popover without requiring Accessibility permission.
enum GlobalHotKeyPreset: String, CaseIterable, Identifiable, Sendable {
    case off = "off"
    case optionShiftP = "opt_shift_p"
    case controlOptionP = "ctrl_opt_p"
    case commandShiftP = "cmd_shift_p"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "关"
        case .optionShiftP: return "⌥⇧P"
        case .controlOptionP: return "⌃⌥P"
        case .commandShiftP: return "⌘⇧P"
        }
    }

    var keyCode: UInt32 {
        UInt32(kVK_ANSI_P)
    }

    var carbonModifiers: UInt32 {
        switch self {
        case .off:
            return 0
        case .optionShiftP:
            return UInt32(optionKey | shiftKey)
        case .controlOptionP:
            return UInt32(controlKey | optionKey)
        case .commandShiftP:
            return UInt32(cmdKey | shiftKey)
        }
    }
}

/// Zero-polling, zero-permission global hotkey manager backed by Carbon `RegisterEventHotKey`.
@MainActor
final class GlobalHotKeyManager {
    private static let hotKeySignature: OSType = 0x50554C53 // 'PULS'
    private static let hotKeyIDValue: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var onTrigger: (() -> Void)?

    func register(preset: GlobalHotKeyPreset, onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        unregisterHotKeyOnly()

        guard preset != .off else { return }
        installHandlerIfNeeded()

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyIDValue)
        let status = RegisterEventHotKey(
            preset.keyCode,
            preset.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
        }
    }

    func unregister() {
        unregisterHotKeyOnly()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        onTrigger = nil
    }

    private func unregisterHotKeyOnly() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr,
                      hotKeyID.signature == GlobalHotKeyManager.hotKeySignature,
                      hotKeyID.id == GlobalHotKeyManager.hotKeyIDValue else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    manager.onTrigger?()
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &handler
        )
        if status == noErr {
            eventHandlerRef = handler
        }
    }
}
