// Skydive Remote: the one-hold Talk button on the stream. Hold to talk into
// the Mac (its focused app, or the virtual microphone); lift to end. It and
// the tray's Hold to Talk share one press (SkydivePhoneHost.pressDown/Up).

import SkydiveCore
import SkydivePhone
import SwiftUI
import UIKit

struct SkydiveThumbMic: View {
    @ObservedObject var host: SkydivePhoneHost
    @ObservedObject var mic: PhoneMicStreamer
    /// Where it sits, from `ThumbMicPlacement` (container coordinates).
    let frame: CGRect
    /// Where its status line may go, and what that keeps clear of (the
    /// Request Control prompt, the Control chip, the controls and rails).
    let statusSafe: CGRect
    let statusAvoiding: [CGRect]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var pressing = false
    @State private var downAt: Date?
    @State private var lingering: String?
    /// The press that already got its "ready" haptic (one per press).
    @State private var readyGeneration: UInt32?
    /// The missing setup step's action stays offered for a moment after a blocked hold.
    @State private var offersSetup = false
    /// VoiceOver's Start Talking: a press with no finger, ended by Stop or this timeout.
    @State private var accessibleTimeout: DispatchWorkItem?
    static let accessibleLimit: TimeInterval = 30
    static let quickTap: TimeInterval = 0.3
    /// Dictate: sliding this far from the touch-down point and lifting cancels the press.
    static let cancelDistance: CGFloat = 90
    @State private var cancelArmed = false

    var body: some View {
        let status = ThumbMicPlacement.statusFrame(button: frame, size: statusSize, safe: statusSafe,
                                                   avoiding: statusAvoiding)
        ZStack {
            statusBubble
                .frame(width: status.width, height: status.height, alignment: status.midX < frame.minX ? .trailing : .center)
                .position(x: status.midX, y: status.midY)
            button
                .position(x: frame.midX, y: frame.midY)
        }
        .onChange(of: host.setupNote) { note in
            guard let note else { return }
            UIAccessibility.post(notification: .announcement, argument: note)
            linger(note)
        }
        .onChange(of: host.talk) { status in
            guard let status else { return }
            if status.phase == .listening { routeReady(status.generation) }
            if status.phase == .blocked || status.phase == .listening {
                UIAccessibility.post(notification: .announcement, argument: SkydivePhoneHost.talkLine(status))
            }
            if status.phase == .blocked, host.setupAction != nil { offerSetup() }
            // A blocked press, or one that may still be listening, stays said for a moment.
            guard status.phase == .blocked || status.mayStillListen else { return }
            linger(SkydivePhoneHost.talkLine(status))
        }
        .onChange(of: host.dictate.note) { note in
            guard let note else { return }
            UIAccessibility.post(notification: .announcement, argument: note)
            linger(note)
        }
        .onChange(of: mic.lastProblem) { problem in
            // Microphone access off, no input: said on the mic, not only in the tray.
            if let problem { linger(problem) }
        }
        .onChange(of: mic.state) { state in
            // A Mac without focused Talk sends no "listening": capture running is ready.
            if case .live(_, let generation) = state, !host.talksToFocusedApp { routeReady(generation) }
            if !state.isLive { endAccessiblePress() }
        }
        .onDisappear {
            host.pressUp(.thumb)
            endAccessiblePress()
        }
    }

    private var button: some View {
        ZStack {
            Circle()
                .fill(fill)
                .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            if isLive {
                // Input meter: how loud the phone hears you.
                Circle()
                    .trim(from: 0, to: CGFloat(min(1, max(0.04, mic.level * 2))))
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(3)
                    .animation(reduceMotion ? nil : .linear(duration: 0.1), value: mic.level)
            }
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(isLive || pressing ? Color.white : Color.primary)
        }
        .frame(width: ThumbMicPlacement.size, height: ThumbMicPlacement.size)
        .scaleEffect(pressing && !reduceMotion ? 1.08 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pressing)
        .contentShape(Circle())
        // The touch is latched: drifting off the button keeps talking; lifting anywhere ends it.
        // A Dictate press alone can be cancelled: slide well away, then lift.
        .gesture(DragGesture(minimumDistance: 0)
            .updating($pressing) { _, state, _ in state = true }
            .onChanged { value in
                guard host.isDictatePress else {
                    if cancelArmed { cancelArmed = false }
                    return
                }
                let armed = hypot(value.translation.width, value.translation.height) > Self.cancelDistance
                if armed != cancelArmed {
                    cancelArmed = armed
                    UISelectionFeedbackGenerator().selectionChanged()
                }
            })
        // GestureState resets on lift and on cancellation alike, so every touch-down ends.
        .onChange(of: pressing) { down in down ? touchDown() : lift() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        // The status line is hidden from VoiceOver because this says the same.
        .accessibilityValue(bubbleLine ?? host.talk.map(SkydivePhoneHost.talkLine) ?? "")
        .accessibilityHint(handsFree ? "Double-tap to mute hands-free."
                           : dictating ? "Touch and hold to dictate. Lift to finish, or slide away and lift to cancel."
                           : "Touch and hold to talk to the Mac. Lift to stop.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: isLive ? "Stop Talking" : "Start Talking") {
            isLive ? stopFromAccessibility() : startFromAccessibility()
        }
        .accessibilityIdentifier("talkThumb")
    }

    // MARK: Press

    private func touchDown() {
        lingering = nil
        offersSetup = false
        if handsFree {
            // Hands-free is turned on only in the tray; here it can only be muted.
            mic.stop(.userMuted)
            return
        }
        downAt = Date()
        host.pressDown(.thumb)
    }

    private func lift() {
        if cancelArmed {
            cancelArmed = false
            host.cancelPress(.thumb)
            downAt = nil
            return
        }
        host.pressUp(.thumb)
        if let downAt, Date().timeIntervalSince(downAt) < Self.quickTap, host.talk?.phase != .blocked {
            linger("Hold to talk")
        }
        downAt = nil
    }

    private func routeReady(_ generation: UInt32) {
        guard readyGeneration != generation else { return }
        readyGeneration = generation
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func offerSetup() {
        offersSetup = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { offersSetup = false }
    }

    private func linger(_ line: String) {
        lingering = line
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if lingering == line { lingering = nil } }
    }

    private func startFromAccessibility() {
        host.pressDown(.thumb)
        let timeout = DispatchWorkItem { [host] in host.pressUp(.thumb) }
        accessibleTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.accessibleLimit, execute: timeout)
    }

    private func stopFromAccessibility() {
        if handsFree { mic.stop(.userMuted) } else { host.pressUp(.thumb) }
        endAccessiblePress()
    }

    private func endAccessiblePress() {
        accessibleTimeout?.cancel()
        accessibleTimeout = nil
    }

    // MARK: Look

    private var isLive: Bool { mic.state.isLive }
    private var handsFree: Bool { if case .live(.handsFree, _) = mic.state { true } else { false } }

    private var accessibilityLabel: String {
        if handsFree { return "Mute hands-free" }
        if dictating { return isLive ? "Dictating" : "Dictate" }
        return isLive ? "Talking to the Mac" : "Talk"
    }

    /// Dictate is chosen and the Mac speaks it: presses become text, never audio.
    private var dictating: Bool { host.voiceMode == .dictate && host.dictatesToMac }

    private var fill: AnyShapeStyle {
        if cancelArmed { return AnyShapeStyle(Color.gray) }
        if isLive { return AnyShapeStyle(Color.red) }
        if pressing { return AnyShapeStyle(Color.accentColor) }
        return AnyShapeStyle(.regularMaterial)
    }

    /// Never color alone: the symbol changes with the state too.
    private var icon: String {
        if handsFree { return "mic.slash.fill" }
        if cancelArmed { return "xmark" }
        if host.talk?.phase == .blocked, !isLive { return "exclamationmark.triangle.fill" }
        if host.tray.dictateText { return isLive ? "text.bubble.fill" : "text.bubble" }
        return isLive ? "waveform" : "mic"
    }

    /// Room for the line (one or two), plus the setup action when it's offered.
    private var statusSize: CGSize {
        let lines: CGFloat = (bubbleLine?.count ?? 0) > 30 ? 2 : 1
        return CGSize(width: 240, height: 16 + 18 * lines + (setupAction != nil ? 44 : 0) + (showsModeChip ? 36 : 0) + (showsDraftButton ? 36 : 0))
    }

    /// Only the missing step the phone itself can take, and only between holds.
    private var setupAction: SkydivePhoneHost.SetupAction? {
        guard offersSetup, !pressing, !isLive else { return nil }
        return host.setupAction
    }

    /// Mode and destination, between presses, wherever the Mac speaks Dictate.
    private var showsModeChip: Bool { host.dictatesToMac && !pressing && !isLive && !handsFree }
    /// A draft waits after its sheet was swiped away.
    private var showsDraftButton: Bool { host.dictate.hasDraft && !host.dictateReviewShown && !pressing && !isLive }

    private var modeChipTitle: String {
        guard host.voiceMode == .dictate else { return "Live Voice" }
        guard let status = host.dictateStatus else { return "Dictate" }
        guard status.ready else { return "Dictate · unavailable" }
        guard let destination = status.destination, destination.delivery != .reviewOnly else { return "Dictate · review only" }
        return "Dictate → \(destination.label)"
    }

    private var modeChip: some View {
        Button {
            host.setVoiceMode(host.voiceMode == .dictate ? .liveVoice : .dictate)
            if host.voiceMode == .dictate, let status = host.dictateStatus, !status.ready { linger(status.detail) }
        } label: {
            Label(modeChipTitle, systemImage: host.voiceMode == .dictate ? "text.bubble" : "waveform")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice: \(modeChipTitle)")
        .accessibilityHint(host.voiceMode == .dictate ? "Double-tap for Live Voice." : "Double-tap for Dictate.")
        .accessibilityIdentifier("talkModeChip")
    }

    @ViewBuilder
    private var statusBubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if showsModeChip { modeChip }
            if showsDraftButton {
                Button {
                    host.dictateReviewShown = true
                } label: {
                    Label("Review draft", systemImage: "text.badge.checkmark")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Capsule().fill(Color.accentColor))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("dictate.reviewDraft")
            }
            if let line = bubbleLine {
                Text(line)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .fixedSize(horizontal: false, vertical: true)
                    .allowsHitTesting(false)   // never in the way of a touch meant for the Mac
                    .accessibilityHidden(true)   // the button's value says the same
                    .accessibilityIdentifier("talkThumbStatus")
            }
            if let action = setupAction {
                Button {
                    offersSetup = false
                    host.performSetupAction()
                } label: {
                    Text(action.title)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(Color.accentColor))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("talkSetupAction")
            }
        }
        .transition(.opacity)
    }

    private var bubbleLine: String? {
        if handsFree { return "Hands-free · tap to mute" }
        if cancelArmed { return "Release to cancel" }
        if (pressing || isLive), host.isDictatePress {
            return isLive ? "Dictating · slide away to cancel" : "Getting ready…"
        }
        if case .transcribing = host.dictate.phase, !pressing { return "Turning it into text on the Mac…" }
        if pressing || isLive {
            if let talk = host.talk { return SkydivePhoneHost.talkLine(talk) }
            return isLive ? "Talking" : "Getting ready…"
        }
        return lingering
    }
}

/// Mounts the button over the stream when the Mac takes Talk. The same button
/// stays mounted through View Only, requesting Control, Control and the
/// keyboard (its slot comes from `ThumbMicPlacement`, which only gives up when
/// the safe area can't hold it), and it doesn't move during a live press.
struct SkydiveThumbMicLayer: View {
    static let bellSize = CGSize(width: 36, height: 36)

    @ObservedObject var host: SkydivePhoneHost
    @ObservedObject var mic: PhoneMicStreamer
    let frame: CGRect?
    /// Agent alerts' bell: its own slot next to the mic (`ThumbMicPlacement.slot`).
    let bellFrame: CGRect?
    let statusSafe: CGRect
    let statusAvoiding: [CGRect]
    let hidden: Bool
    /// Where a live press began: the button stays under the finger until it ends.
    @State private var pressFrame: CGRect?

    var body: some View {
        ZStack {
            if host.available, host.tray.features.contains(.micStream), !hidden, let shown = pressFrame ?? frame {
                SkydiveThumbMic(host: host, mic: mic, frame: shown, statusSafe: statusSafe,
                                statusAvoiding: statusAvoiding + [bellFrame].compactMap { $0 })
                    .onChange(of: mic.state.isLive) { live in pressFrame = live ? shown : nil }
                // Agent alerts: whatever the agent mode (Manual included); hidden during a live press.
                if !mic.state.isLive, let bellFrame {
                    AgentAlertBell()
                        .position(x: bellFrame.midX, y: bellFrame.midY)
                        .transition(.opacity)
                }
            } else if host.available, !hidden, let frame {
                // No Talk on this Mac: the bell keeps the mic's place.
                AgentAlertBell()
                    .position(x: frame.midX, y: frame.midY)
                    .transition(.opacity)
            }
        }
        // Dictate's review: a draft is never sent from anywhere else.
        .sheet(isPresented: $host.dictateReviewShown) { DictateReviewSheet(host: host) }
    }
}
