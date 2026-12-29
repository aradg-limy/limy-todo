import Carbon.HIToolbox
import Foundation

enum Shortcut: String, CaseIterable, Identifiable {
    case optionSpace, controlOptionSpace, controlOptionT, off

    static var saved: Shortcut {
        UserDefaults.standard.string(forKey: "shortcut").flatMap(Shortcut.init) ?? .optionSpace
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .optionSpace: "Option + Space"
        case .controlOptionSpace: "Control + Option + Space"
        case .controlOptionT: "Control + Option + T"
        case .off: "Off"
        }
    }

    var keys: (code: Int, modifiers: Int)? {
        switch self {
        case .optionSpace: (kVK_Space, optionKey)
        case .controlOptionSpace: (kVK_Space, controlKey | optionKey)
        case .controlOptionT: (kVK_ANSI_T, controlKey | optionKey)
        case .off: nil
        }
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: "shortcut")
    }
}

final class HotKey {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
    }

    func register(_ shortcut: Shortcut) -> Bool {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        guard let keys = shortcut.keys else { return true }
        guard installHandler() else { return false }
        let id = EventHotKeyID(signature: 0x544f_444f, id: 1)
        return RegisterEventHotKey(
            UInt32(keys.code), UInt32(keys.modifiers), id, GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive), &reference) == noErr
    }

    private func installHandler() -> Bool {
        guard handler == nil else { return true }
        var kind = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        return InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, context in
                guard let context else { return OSStatus(eventNotHandledErr) }
                let address = Int(bitPattern: context)
                MainActor.assumeIsolated {
                    guard let raw = UnsafeRawPointer(bitPattern: address) else { return }
                    Unmanaged<HotKey>.fromOpaque(raw).takeUnretainedValue().action()
                }
                return noErr
            }, 1, &kind, pointer, &handler) == noErr
    }
}
