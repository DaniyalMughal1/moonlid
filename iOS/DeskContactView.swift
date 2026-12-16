import AVFoundation
import SwiftUI

/// Deliberately independent of the receiver, pairing and remote input.
struct DeskContactView: View {
    @Environment(\.scenePhase) private var scene
    @State private var showDesk = true
    @State private var runID: UUID?
    @State private var camera: DeskCamera?
    @State private var frame: DeskFrame?
    @State private var failure: String?
    @State private var orientation = UIInterfaceOrientation.unknown

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            ScrollView {
                VStack(spacing: 16) {
                    if let frame {
                        let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 12))
                        layout {
                            preview(frame)
                                .frame(maxWidth: wide ? geometry.size.width * 0.47 : .infinity,
                                       maxHeight: max(180, geometry.size.height * (wide ? 0.72 : 0.46)))
                            controls(frame)
                        }
                    } else if runID == nil {
                        introduction
                    } else {
                        ProgressView("Starting front camera…")
                    }
                }
                .padding()
            }
            .onChange(of: geometry.size) { _ in
                if runID != nil, orientation != ActiveScene.windowScene?.interfaceOrientation {
                    stop()
                    failure = String(localized: "Orientation changed. Start again with the phone in its new position.")
                }
            }
        }
        .navigationTitle("Camera Trackpad Test")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if runID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("Stop") { stop() }
                }
            }
        }
        .onChange(of: scene) { phase in
            if phase == .background || (phase == .inactive && camera != nil) { stop() }
        }
        .onDisappear { stop() }
        .task(id: runID) { if let runID { await run(runID) } }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Front camera test", systemImage: "hand.point.down")
                .font(.title3.bold())
            setupDiagram
            Text("Stand your phone upright on the desk with the screen facing you. Move your hand away from the phone until you see your fingertips in the preview.")
            Text("Keep your palm down and record two poses, fingers resting and fingers lifted. Try landscape if you need the camera closer to the desk.")
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button("Start Camera") { start() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("deskCameraStart")
            Text("Video, depth and phone tilt stay on this device. Nothing is saved or sent to the Mac. Stopping clears calibration.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 530, alignment: .leading)
    }

    private var setupDiagram: some View {
        Canvas { context, size in
            context.translateBy(x: size.width / 2 - 140, y: 0)
            // Side view. The lower edge of the field of view meets the
            // desk some distance from an upright phone.
            let lens = CGPoint(x: 245, y: 14)
            let edge = CGPoint(x: 125, y: 100)
            var cone = Path()
            cone.move(to: lens)
            cone.addLine(to: CGPoint(x: 10, y: 14))
            cone.addLine(to: CGPoint(x: 10, y: 100))
            cone.addLine(to: edge)
            cone.closeSubpath()
            context.fill(cone, with: .color(.teal.opacity(0.12)))
            var desk = Path()
            desk.move(to: CGPoint(x: 10, y: 101))
            desk.addLine(to: CGPoint(x: 274, y: 101))
            context.stroke(desk, with: .color(.secondary), lineWidth: 2)
            context.fill(Path(roundedRect: CGRect(x: 245, y: 6, width: 10, height: 95), cornerRadius: 3),
                         with: .color(.primary))
            var ray = Path()
            ray.move(to: lens)
            ray.addLine(to: edge)
            context.stroke(ray, with: .color(.teal), style: StrokeStyle(lineWidth: 2, dash: [4, 4]))
            context.fill(Path(ellipseIn: CGRect(x: 242, y: 10, width: 8, height: 8)), with: .color(.teal))
            context.fill(Path(roundedRect: CGRect(x: 10, y: 98, width: 115, height: 5), cornerRadius: 2),
                         with: .color(.teal))
            context.draw(Text("Fingers").font(.callout.bold()), at: CGPoint(x: 67, y: 60))
            context.draw(Image(systemName: "hand.point.down.fill"), at: CGPoint(x: 67, y: 84))
            context.draw(Text("Blind spot").font(.caption), at: CGPoint(x: 197, y: 84))
        }
        .frame(height: 110)
        .accessibilityHidden(true)
    }

    private func preview(_ frame: DeskFrame) -> some View {
        Image(decorative: frame.image, scale: 1)
            .resizable()
            .scaledToFit()
            .scaleEffect(x: -1, y: 1)
            .overlay {
                GeometryReader { geo in
                    if showDesk, let desk = frame.desk {
                        Canvas { context, size in
                            var dots = Path()
                            for point in desk.points {
                                let x = (1 - point.x) * size.width, y = point.y * size.height
                                dots.addEllipse(in: CGRect(x: x - 1.6, y: y - 1.6, width: 3.2, height: 3.2))
                            }
                            context.stroke(dots, with: .color(.black.opacity(0.5)), lineWidth: 1)
                            context.fill(dots, with: .color(.mint))
                        }
                        .allowsHitTesting(false)
                    }
                    ForEach(frame.tips.indices, id: \.self) { i in
                        if let p = frame.tips[i] {
                            let state = frame.calibration.fingers.isEmpty ? DeskFinger.State.unknown : frame.calibration.fingers[i].state
                            Text(i == 0 ? "I" : "M")
                                .font(.caption.bold())
                                .foregroundStyle(.black)
                                .frame(width: 22, height: 22)
                                .background(color(state), in: Circle())
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                                .position(x: (1 - p.x) * geo.size.width,
                                          y: p.y * geo.size.height)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityLabel("Camera preview with fingertip markers")
    }

    private func color(_ state: DeskFinger.State) -> Color {
        switch state {
        case .unknown: .white
        case .touching: .green
        case .hover: .cyan
        }
    }

    private func controls(_ frame: DeskFrame) -> some View {
        let lab = frame.calibration
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { showDesk.toggle() } label: {
                    Label(showDesk ? "Hide desk guide" : "Show desk guide",
                          systemImage: showDesk ? "eye.slash" : "eye")
                }
                Spacer()
                if frame.verticalFOV > 0 {
                    Text("≈ \(frame.verticalFOV)° vertical view").monospacedDigit()
                }
            }
            .font(.footnote)
            if let problem = lab.problem {
                Text(message(problem)).font(.footnote).foregroundStyle(.orange)
            }
            if lab.step == .test {
                ForEach(lab.fingers.indices, id: \.self) { i in
                    let finger = lab.fingers[i]
                    HStack {
                        Text(i == 0 ? "Index" : "Middle").fontWeight(.medium)
                        Spacer()
                        switch finger.state {
                        case .unknown: Text("Unknown").foregroundStyle(.secondary)
                        case .touching: Label("Touch", systemImage: "circle.fill").foregroundStyle(.green)
                        case .hover: Label("Hover", systemImage: "circle").foregroundStyle(.blue)
                        }
                        Text("\(finger.count) hits").monospacedDigit()
                    }
                    if let delta = finger.difference {
                        switch finger.source {
                        case .depth:
                            Text("Depth · Lift \(Int(delta.rounded())) mm")
                                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        case .pose:
                            Text("Pose estimate · \(Int((100 * delta / finger.separation).rounded()))% of calibrated lift")
                                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        switch finger.source {
                        case .depth: Text("Depth lost. Move a little farther from the phone.").font(.caption)
                        case .pose: Text("Keep this fingertip and its knuckle visible.").font(.caption)
                        }
                    }
                }
                Text("Slide, hover and tap. A hit counts when a finger goes from hover to touch. Pose estimates depend on how you bend your fingers.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Clear Hits") { camera?.perform(.clearCounts) }
                    Spacer()
                    Button("Recalibrate") { camera?.perform(.reset) }
                }
            } else {
                let step = lab.step
                switch step {
                case .rest:
                    Text("1 of 2 · Touch").font(.headline)
                    Text("Rest your index and middle fingertips slightly apart. Keep the I and M markers visible.")
                    if showDesk {
                        Text(frame.desk == nil
                             ? "No clear desk patch yet. You can still record both poses when your fingers are visible."
                             : "Green dots show the desk detected around your hand.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                case .hover:
                    Text("2 of 2 · Hover").font(.headline)
                    Text("Leave your palm on the desk. Lift both fingers 1–2 cm above the same spots and hold still.")
                case .test: EmptyView()
                }
                HStack(spacing: 18) {
                    ForEach(frame.readings.indices, id: \.self) { i in
                        let reading = frame.readings[i]
                        HStack(spacing: 5) {
                            Text(i == 0 ? "Index" : "Middle").bold()
                            if reading.height != nil {
                                Text("Depth")
                            } else if reading.pose != nil {
                                Text("Pose")
                            } else {
                                Text("Searching…").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .font(.footnote)
                if frame.readings.contains(where: { $0.height == nil && $0.pose == nil }) {
                    Text("Slide your hand farther from the phone until the camera sees your fingertips and knuckles.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Button(step == .rest ? "Record Touch" : "Record Hover") { camera?.perform(.measure) }
                        .buttonStyle(.borderedProminent)
                        .disabled(lab.collecting || frame.readings.contains { $0.height == nil && $0.pose == nil })
                    if step == .hover {
                        Button("Start Over") { camera?.perform(.reset) }
                    }
                }
                if lab.collecting {
                    ProgressView(value: lab.progress)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func message(_ problem: DeskCalibration.Problem) -> String {
        switch problem {
        case .missingTips: String(localized: "Tracking paused. Show both fingers and their knuckles, then retry.")
        case .unclearContact: String(localized: "The two poses looked too similar. Try lifting your fingers a little higher with your palm down.")
        case .moved: String(localized: "Phone tilt changed. Record both poses again.")
        }
    }

    private func start() {
        orientation = ActiveScene.windowScene?.interfaceOrientation ?? .portrait
        runID = UUID()
    }

    private func stop() {
        runID = nil
        camera?.stop()
        camera = nil
        frame = nil
        failure = nil
    }

    private func run(_ id: UUID) async {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            if runID == id {
                stop()
                failure = String(localized: "Allow camera access for Moonlid in iPhone or iPad Settings to run this test.")
            }
            return
        }
        guard runID == id, !Task.isCancelled else { return }
        let capture = DeskCamera()
        camera = capture
        let watchdog = Task {
            let startTime = CACurrentMediaTime()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard runID == id, !Task.isCancelled else { return }
                let age = CACurrentMediaTime() - (frame?.timestamp ?? startTime)
                if age > (frame == nil ? 8 : 1.5) {
                    stop()
                    failure = String(localized: "The front camera stopped. Check the lens and try again.")
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            for try await next in capture.start(orientation: orientation) {
                guard runID == id, !Task.isCancelled else { return }
                frame = next
            }
        } catch {
            guard runID == id else { return }
            stop()
            if case DeskCamera.Failure.unsupported = error {
                failure = String(localized: "This test requires a compatible front TrueDepth camera.")
            } else {
                failure = String(localized: "Couldn’t start the front camera. Close other camera apps and retry.")
            }
        }
    }
}
