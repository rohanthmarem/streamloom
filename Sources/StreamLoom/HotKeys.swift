import Carbon.HIToolbox
import Foundation
import StreamLoomCore

@MainActor
final class HotKeyCenter {
    private var references: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private let onMode: (EnhancementMode) -> Void
    nonisolated(unsafe) private static var current: HotKeyCenter?

    static let keyCodes: [EnhancementMode: Int] = [.off: kVK_ANSI_0, .regular: kVK_ANSI_1, .sports: kVK_ANSI_2, .movie: kVK_ANSI_3]
    static let signature: OSType = 0x534C_4F4D

    init(onMode: @escaping (EnhancementMode) -> Void) {
        self.onMode = onMode
    }

    func register() -> Bool {
        HotKeyCenter.current = self
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr, identifier.signature == HotKeyCenter.signature,
                  let mode = EnhancementMode.allCases.first(where: { $0.hotKeyDigit == Int(identifier.id) }) else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { HotKeyCenter.current?.onMode(mode) }
            }
            return noErr
        }, 1, &eventType, nil, &handler)
        guard status == noErr else { return false }
        var allRegistered = true
        for (mode, keyCode) in HotKeyCenter.keyCodes {
            var reference: EventHotKeyRef?
            let identifier = EventHotKeyID(signature: HotKeyCenter.signature, id: UInt32(mode.hotKeyDigit))
            let result = RegisterEventHotKey(UInt32(keyCode), UInt32(optionKey | cmdKey), identifier, GetApplicationEventTarget(), 0, &reference)
            if result == noErr, let reference { references.append(reference) } else { allRegistered = false }
        }
        return allRegistered
    }
}
