import AppKit
import SkydiveCore
import SwiftUI

/// "Other Time / Until…": a compact picker for a custom length or a local end time. It shows
/// when the session would end (saying "tomorrow" when it would), and Start stays disabled until
/// the choice is within 1 minute to 24 hours.
struct KeepAwakeUntilView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case duration, until
        var id: String { rawValue }
    }

    @State var mode: Mode = .duration
    @State var hours = 1
    @State var minutes = 30
    @State var endTime: Date
    var now: () -> Date = Date.init
    var calendar: Calendar = .autoupdatingCurrent
    var clock = KeepAwakeClock()
    var replacing = false
    var onStart: (Int) -> Void
    var onCancel: () -> Void

    init(initialEnd: Date, replacing: Bool, mode: Mode = .duration, now: @escaping () -> Date = Date.init,
         onStart: @escaping (Int) -> Void, onCancel: @escaping () -> Void) {
        _endTime = State(initialValue: initialEnd)
        _mode = State(initialValue: mode)
        self.replacing = replacing
        self.now = now
        self.onStart = onStart
        self.onCancel = onCancel
    }

    private var choice: CustomSessionEnd {
        switch mode {
        case .duration: return .duration(hours: hours, minutes: minutes)
        case .until:
            let parts = calendar.dateComponents([.hour, .minute], from: endTime)
            return .until(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { _ in
            let current = now()
            let result = choice.resolve(now: current, calendar: calendar)
            VStack(alignment: .leading, spacing: 12) {
                Picker("Keep awake", selection: $mode) {
                    Text("For").tag(Mode.duration)
                    Text("Until").tag(Mode.until)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("keepAwake.until.mode")

                switch mode {
                case .duration:
                    HStack(spacing: 8) {
                        Stepper(value: $hours, in: 0...24) {
                            Text("\(hours) hr").monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                        }
                        .accessibilityLabel("Hours")
                        .accessibilityValue("\(hours)")
                        .accessibilityIdentifier("keepAwake.until.hours")
                        Stepper(value: $minutes, in: 0...55, step: 5) {
                            Text("\(minutes) min").monospacedDigit().frame(minWidth: 52, alignment: .trailing)
                        }
                        .accessibilityLabel("Minutes")
                        .accessibilityValue("\(minutes)")
                        .accessibilityIdentifier("keepAwake.until.minutes")
                    }
                case .until:
                    DatePicker("End time", selection: $endTime, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.field)
                        .accessibilityIdentifier("keepAwake.until.time")
                }

                Group {
                    switch result {
                    case .success(let resolved):
                        Text(clock.ends(resolved.end, now: current))
                            + Text(" · ") + Text(clock.remaining(resolved.end.timeIntervalSince(current)))
                    case .failure(let problem):
                        Text(problem.localizedDescription).foregroundStyle(.red)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("keepAwake.until.summary")

                if replacing {
                    Text("Replaces the current session.").font(.caption).foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel, action: onCancel)
                        .keyboardShortcut(.cancelAction)
                    Button("Start") {
                        if case .success(let resolved) = result { onStart(resolved.minutes) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!result.isSuccess)
                    .accessibilityIdentifier("keepAwake.until.start")
                }
            }
            .padding(16)
            .frame(width: 300)
        }
    }
}

private extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// Shows `KeepAwakeUntilView` in a small floating panel near the menu bar.
@MainActor
final class KeepAwakeUntilPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?

    func show(replacing: Bool, onStart: @escaping (Int) -> Void) {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let initialEnd = Calendar.autoupdatingCurrent.date(byAdding: .hour, value: 2, to: Date()) ?? Date()
        let view = KeepAwakeUntilView(initialEnd: initialEnd, replacing: replacing, onStart: { [weak self] minutes in
            self?.close()
            onStart(minutes)
        }, onCancel: { [weak self] in self?.close() })
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = String(localized: "Keep Awake For or Until")
        panel.contentViewController = NSHostingController(rootView: view)
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.center()
        self.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        panel = nil
    }
}
