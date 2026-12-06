import ApplicationServices
import Foundation

/// Refcon payload for the AXObserver C callback; holds the owner weakly so a late callback cannot dangle.
private final class ObserverBox {
    weak var owner: MenuOpenObserver?
    let pid: pid_t
    init(owner: MenuOpenObserver, pid: pid_t) { self.owner = owner; self.pid = pid }
}

@MainActor
final class MenuOpenObserver {
    private struct Entry {
        let observer: AXObserver
        let application: AXUIElement
        let box: Unmanaged<ObserverBox>
    }

    var onMenuOpened: ((pid_t, AXUIElement) -> Void)?
    // nonisolated(unsafe) so deinit (nonisolated; `isolated deinit` needs macOS 15) can clean up.
    // Owners are @MainActor objects, so the last release, and thus deinit, happens on the main thread.
    nonisolated(unsafe) private var entries: [pid_t: Entry] = [:]

    deinit {
        for entry in entries.values { Self.teardown(entry) }
    }

    func observe(pids: Set<pid_t>) {
        guard AXIsProcessTrusted() else {
            stopAll()
            return
        }
        for pid in entries.keys where !pids.contains(pid) { remove(pid) }
        for pid in pids where entries[pid] == nil { add(pid) }
    }

    func stopAll() {
        for pid in Array(entries.keys) { remove(pid) }
    }

    fileprivate func deliver(pid: pid_t, element: AXUIElement) {
        guard entries[pid] != nil else { return }
        onMenuOpened?(pid, element)
    }

    private func add(_ pid: pid_t) {
        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            let box = Unmanaged<ObserverBox>.fromOpaque(refcon).takeUnretainedValue()
            // The observer source is on the main run loop, so this runs on the main thread.
            MainActor.assumeIsolated { box.owner?.deliver(pid: box.pid, element: element) }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let observer = created else { return }

        let box = Unmanaged.passRetained(ObserverBox(owner: self, pid: pid))
        let application = AXUIElementCreateApplication(pid)
        guard AXObserverAddNotification(observer, application, kAXMenuOpenedNotification as CFString, box.toOpaque()) == .success else {
            box.release()
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        entries[pid] = Entry(observer: observer, application: application, box: box)
    }

    private func remove(_ pid: pid_t) {
        guard let entry = entries.removeValue(forKey: pid) else { return }
        Self.teardown(entry)
    }

    private nonisolated static func teardown(_ entry: Entry) {
        AXObserverRemoveNotification(entry.observer, entry.application, kAXMenuOpenedNotification as CFString)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(entry.observer), .defaultMode)
        entry.box.release()
    }
}
