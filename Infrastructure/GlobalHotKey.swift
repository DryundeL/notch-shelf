import Carbon
import Foundation

@MainActor
final class GlobalHotKey {
    enum RegistrationError: Error, Equatable { case conflict, failed(OSStatus) }

    var onPressed: (() -> Void)?

    private static let signature: OSType = 0x4E534846 // 'NSHF'
    private static let hotKeyID: UInt32 = 1

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    func register(_ hotKey: HotKey) throws {
        unregister()
        guard hotKey.isValid else { throw RegistrationError.failed(OSStatus(paramErr)) }
        try installHandlerIfNeeded()

        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        let status = RegisterEventHotKey(hotKey.keyCode, hotKey.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            removeHandler()
            throw status == OSStatus(eventHotKeyExistsErr) ? RegistrationError.conflict : RegistrationError.failed(status)
        }
        hotKeyRef = ref
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        removeHandler()
    }

    static func displayString(_ hotKey: HotKey) -> String {
        HotKeyFormatter.string(for: hotKey)
    }

    private func installHandlerIfNeeded() throws {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == GlobalHotKey.signature, id.id == GlobalHotKey.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            let target = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            // Application-target Carbon handlers are dispatched on the main thread.
            MainActor.assumeIsolated { target.onPressed?() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &ref)
        guard status == noErr, let ref else { throw RegistrationError.failed(status) }
        handlerRef = ref
    }

    private func removeHandler() {
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
    }
}
