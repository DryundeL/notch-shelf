import Carbon
import Foundation

/// Userdata for the Carbon handler; holds the owner weakly so a late event cannot reach freed memory.
private final class HotKeyBox {
    weak var owner: GlobalHotKey?
    init(owner: GlobalHotKey) { self.owner = owner }
}

@MainActor
final class GlobalHotKey {
    enum RegistrationError: Error, Equatable { case conflict, failed(OSStatus) }

    var onPressed: (() -> Void)?

    private static let signature: OSType = 0x4E534846 // 'NSHF'
    private static let hotKeyID: UInt32 = 1

    // nonisolated(unsafe) so deinit (nonisolated; `isolated deinit` needs macOS 15) can clean up.
    // Owners are @MainActor objects, so the last release, and thus deinit, happens on the main thread.
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var handlerRef: EventHandlerRef?
    nonisolated(unsafe) private var box: Unmanaged<HotKeyBox>?

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        box?.release()
    }

    /// Replaces the current registration. On failure (including an invalid hot key) the previous
    /// hot key is already unregistered and nothing is registered.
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
        hotKey.displayString
    }

    private func installHandlerIfNeeded() throws {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let newBox = Unmanaged.passRetained(HotKeyBox(owner: self))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == GlobalHotKey.signature, id.id == GlobalHotKey.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            let box = Unmanaged<HotKeyBox>.fromOpaque(userData).takeUnretainedValue()
            // Application-target Carbon handlers are dispatched on the main thread.
            MainActor.assumeIsolated { box.owner?.onPressed?() }
            return noErr
        }, 1, &spec, newBox.toOpaque(), &ref)
        guard status == noErr, let ref else {
            newBox.release()
            throw RegistrationError.failed(status)
        }
        handlerRef = ref
        box = newBox
    }

    private func removeHandler() {
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        box?.release()
        box = nil
    }
}
