import SwiftUI

/// The compact floating pill shown next to a text selection. A single tap speaks the
/// selection through the same pipeline as the global hotkey; while audio is playing the
/// button turns into a stop control.
struct SelectionHUDView: View {
    @ObservedObject var appState: AppState
    let onSpeak: () -> Void
    let onStop: () -> Void

    private var isActive: Bool {
        appState.isPlaying || appState.isLoading || appState.isSummarizing
            || appState.isTranslating || appState.pendingRequestCount > 0
    }

    var body: some View {
        Button(action: { isActive ? onStop() : onSpeak() }) {
            HStack(spacing: 6) {
                Image(systemName: isActive ? "stop.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text(isActive ? "Stop" : "Speak")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            Capsule(style: .continuous)
                .fill(Color.accentColor)
                .shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 2)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
        )
        .padding(6)
        .fixedSize()
        .animation(.easeInOut(duration: 0.12), value: isActive)
    }
}
