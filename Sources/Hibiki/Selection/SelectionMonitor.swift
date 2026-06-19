import AppKit
import ApplicationServices

/// Tracks the last emitted selection so the HUD only reacts to genuine changes.
private struct SelectionEmissionState {
    private var lastText = ""

    /// Returns the text to emit, or nil when it is empty or unchanged since the last emit.
    mutating func textToEmit(from text: String?) -> String? {
        guard let text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastText = ""
            return nil
        }
        guard text != lastText else { return nil }
        lastText = text
        return text
    }

    mutating func reset() {
        lastText = ""
    }
}

/// Watches for text selection system-wide and reports it to the HUD controller.
///
/// Uses two complementary mechanisms, mirroring the pattern proven in SnapBar:
///   1. AX notifications (`kAXSelectedTextChangedNotification`) for instant updates in
///      apps that post them.
///   2. A low-frequency polling timer as a fallback for apps that do not.
/// Both paths read the selection through `AccessibilityManager.selectionInfoViaAX()`,
/// which never touches the clipboard, so polling is side-effect free.
@MainActor
final class SelectionMonitor {
    /// Called with the captured selection text and its on-screen bounds (Cocoa coords)
    /// whenever a new, non-empty selection appears.
    var onSelectionChanged: ((String, CGRect?) -> Void)?
    /// Called when the selection is cleared (or becomes empty).
    var onSelectionCleared: (() -> Void)?

    private let accessibility = AccessibilityManager.shared
    private let logger = DebugLogger.shared
    private let pollInterval: TimeInterval = 1.0

    private var pollingTimer: Timer?
    private var mouseUpMonitor: Any?
    private var emissionState = SelectionEmissionState()

    private var axObserver: AXObserver?
    private var observedPID: pid_t = 0
    private var appActivationObserver: NSObjectProtocol?

    private var isRunning = false

    func start() {
        guard !isRunning, AXIsProcessTrusted() else { return }
        isRunning = true

        installAXObserver(for: NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)

        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                self?.installAXObserver(for: app.processIdentifier)
            }
        }

        pollingTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.check()
            }
        }

        // Catch drag-selections in apps that don't post AX notifications: re-check shortly
        // after the mouse button is released.
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                self?.check()
            }
        }

        logger.info("Selection monitoring started", source: "SelectionHUD")
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        pollingTimer?.invalidate()
        pollingTimer = nil

        if let mouseUpMonitor {
            NSEvent.removeMonitor(mouseUpMonitor)
        }
        mouseUpMonitor = nil

        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
        }
        appActivationObserver = nil

        removeAXObserver()
        emissionState.reset()
    }

    /// Force a re-check, e.g. right before showing the HUD.
    func refresh() {
        check()
    }

    // MARK: - Selection reading

    private func check() {
        // Ignore while the mouse button is held (selection is still in progress).
        guard (NSEvent.pressedMouseButtons & 1) == 0 else { return }

        let info = accessibility.selectionInfoViaAX()
        guard let text = emissionState.textToEmit(from: info?.text) else {
            if info?.text == nil {
                onSelectionCleared?()
            }
            return
        }
        onSelectionChanged?(text, info?.bounds)
    }

    // MARK: - AX observer

    private func installAXObserver(for pid: pid_t) {
        guard pid != 0, pid != observedPID else { return }
        removeAXObserver()

        var observer: AXObserver?
        guard AXObserverCreate(pid, axNotificationCallback, &observer) == .success,
              let observer else { return }

        let appElement = AXUIElementCreateApplication(pid)
        let context = Unmanaged.passUnretained(self).toOpaque()

        AXObserverAddNotification(observer, appElement, kAXFocusedUIElementChangedNotification as CFString, context)
        AXObserverAddNotification(observer, appElement, kAXSelectedTextChangedNotification as CFString, context)

        if let focused = focusedElement(for: pid) {
            AXObserverAddNotification(observer, focused, kAXSelectedTextChangedNotification as CFString, context)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = observer
        observedPID = pid
    }

    private func removeAXObserver() {
        guard let observer = axObserver else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = nil
        observedPID = 0
    }

    private func focusedElement(for pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused else {
            return nil
        }
        return (focused as! AXUIElement)
    }

    fileprivate func handleAXNotification(_ notification: String) {
        if notification == kAXFocusedUIElementChangedNotification as String,
           let observer = axObserver,
           let focused = focusedElement(for: observedPID) {
            let context = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, focused, kAXSelectedTextChangedNotification as CFString, context)
        }
        check()
    }
}

// AXObserverCallback is a C function pointer and cannot capture context directly;
// `self` travels through the supplied refcon. The observer is removed from the run loop
// in `stop()` before the monitor can be deallocated, so the unretained pointer is safe.
private let axNotificationCallback: AXObserverCallback = { _, _, notification, context in
    guard let context else { return }
    let monitor = Unmanaged<SelectionMonitor>.fromOpaque(context).takeUnretainedValue()
    let name = notification as String
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            monitor.handleAXNotification(name)
        }
    }
}
