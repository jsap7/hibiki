import AppKit
import SwiftUI

/// Where the floating speak button is placed relative to the selection.
enum SelectionHUDPosition: String, CaseIterable, Identifiable {
    case above
    case below

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .above: return "Above selection"
        case .below: return "Below selection"
        }
    }
}

/// Owns the floating selection HUD: starts/stops the `SelectionMonitor`, shows and positions
/// the speak-button panel, and routes taps into the existing TTS pipeline. The HUD is the
/// mouse-driven counterpart to the global hotkey and speaks captured text via the same path.
@MainActor
final class SelectionHUDController {
    private let appState: AppState
    private let monitor = SelectionMonitor()
    private let logger = DebugLogger.shared

    private var panel: NSPanel?
    private var capturedText: String?
    private var dismissMouseMonitor: Any?
    private var dismissKeyMonitor: Any?

    private let edgeGap: CGFloat = 8

    init(appState: AppState = .shared) {
        self.appState = appState
        monitor.onSelectionChanged = { [weak self] text, bounds in
            self?.handleSelection(text: text, bounds: bounds)
        }
        monitor.onSelectionCleared = { [weak self] in
            self?.hide()
        }
    }

    func start() {
        monitor.start()
    }

    func stop() {
        monitor.stop()
        hide()
    }

    // MARK: - Selection handling

    private func handleSelection(text: String, bounds: CGRect?) {
        guard appState.selectionHUDEnabled else {
            hide()
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= max(1, appState.selectionHUDMinLength) else {
            hide()
            return
        }

        guard !isFrontmostAppExcluded() else {
            hide()
            return
        }

        capturedText = text
        show(at: anchorRect(for: bounds))
    }

    private func isFrontmostAppExcluded() -> Bool {
        let excluded = appState.selectionHUDExcludedBundleIDs
        guard !excluded.isEmpty,
              let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return excluded.contains(bundleID)
    }

    // MARK: - Panel lifecycle

    private func show(at anchor: CGRect) {
        let panel = panel ?? makePanel()
        self.panel = panel

        // Size the panel to fit its SwiftUI content.
        if let hosting = panel.contentView as? NSHostingView<SelectionHUDView> {
            let size = hosting.fittingSize
            panel.setContentSize(size)
        }

        panel.setFrameOrigin(origin(for: panel.frame.size, anchor: anchor))
        panel.orderFront(nil)
        installDismissMonitors()
    }

    private func hide() {
        capturedText = nil
        panel?.orderOut(nil)
        removeDismissMonitors()
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 96, height: 36),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false

        let view = SelectionHUDView(
            appState: appState,
            onSpeak: { [weak self] in self?.speakCaptured() },
            onStop: { [weak self] in self?.appState.stopPlayback() }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.frame = panel.contentLayoutRect
        panel.contentView = hosting
        return panel
    }

    private func speakCaptured() {
        guard let text = capturedText else { return }
        Task { @MainActor in
            await appState.speakSelectionText(text)
        }
        // Keep the panel up so it can flip to a Stop control during playback.
    }

    // MARK: - Positioning

    /// Falls back to a small rect at the mouse location when the selection bounds are unknown.
    private func anchorRect(for bounds: CGRect?) -> CGRect {
        if let bounds, bounds.width > 0 || bounds.height > 0 {
            return bounds
        }
        let mouse = NSEvent.mouseLocation
        return CGRect(x: mouse.x, y: mouse.y, width: 1, height: 1)
    }

    private func origin(for panelSize: CGSize, anchor: CGRect) -> CGPoint {
        let position = SelectionHUDPosition(rawValue: appState.selectionHUDPosition) ?? .above
        var x = anchor.midX - panelSize.width / 2
        var y: CGFloat
        switch position {
        case .above:
            y = anchor.maxY + edgeGap
        case .below:
            y = anchor.minY - panelSize.height - edgeGap
        }

        let screen = screenContaining(point: CGPoint(x: anchor.midX, y: anchor.midY))
        if let frame = screen?.visibleFrame {
            x = min(max(x, frame.minX + edgeGap), frame.maxX - panelSize.width - edgeGap)
            // If the preferred edge would clip off-screen, flip to the other side.
            if y + panelSize.height > frame.maxY {
                y = anchor.minY - panelSize.height - edgeGap
            }
            if y < frame.minY {
                y = anchor.maxY + edgeGap
            }
            y = min(max(y, frame.minY + edgeGap), frame.maxY - panelSize.height - edgeGap)
        }
        return CGPoint(x: x, y: y)
    }

    private func screenContaining(point: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    // MARK: - Dismissal

    private func installDismissMonitors() {
        if dismissMouseMonitor == nil {
            dismissMouseMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleOutsideClick()
                }
            }
        }
        if dismissKeyMonitor == nil {
            dismissKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Typing dismisses the HUD unless audio is actively playing.
                    guard let self else { return }
                    if !self.appState.isPlaying { self.hide() }
                }
            }
        }
    }

    private func handleOutsideClick() {
        guard let panel else { return }
        let clickIsInsidePanel = panel.frame.contains(NSEvent.mouseLocation)
        if !clickIsInsidePanel {
            hide()
        }
    }

    private func removeDismissMonitors() {
        if let dismissMouseMonitor {
            NSEvent.removeMonitor(dismissMouseMonitor)
        }
        dismissMouseMonitor = nil
        if let dismissKeyMonitor {
            NSEvent.removeMonitor(dismissKeyMonitor)
        }
        dismissKeyMonitor = nil
    }
}
