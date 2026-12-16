import AVFoundation
import SwiftUI

/// Deliberately independent of the receiver, pairing and remote input.
struct DeskContactView: View {
    @Environment(\.scenePhase) private var scene
    @State private var lens = DeskCamera.Lens.front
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
                    Picker("Depth camera", selection: $lens) {
                        Text("Front · TrueDepth").tag(DeskCamera.Lens.front)
                        Text("Rear · LiDAR").tag(DeskCamera.Lens.rear)
                    }
                    .pickerStyle(.segmented)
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
                        ProgressView("Starting depth camera…")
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
        .onChange(of: lens) { _ in
            let running = runID != nil
            stop()
            if running { start() }
        }
        .onChange(of: scene) { phase in
            if phase == .background || (phase == .inactive && camera != nil) { stop() }
        }
        .onDisappear { stop() }
        .task(id: runID) { if let runID { await run(runID) } }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Test desk contact", systemImage: "hand.point.down")
                .font(.title3.bold())
            Text("Prop your phone securely above a flat, matte desk. Angle the camera down so it can see your whole hand. Keep the phone still during the test.")
            Text("Measure the empty desk, then rest and lift your index and middle fingers. Use your other hand for the controls.")
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Button("Start Camera") { start() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("deskCameraStart")
            Text("Camera and depth data stay on this device. Nothing is saved or sent to the Mac. Stopping clears calibration.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 530, alignment: .leading)
    }

    private func preview(_ frame: DeskFrame) -> some View {
        Image(decorative: frame.image, scale: 1)
            .resizable()
            .scaledToFit()
            .scaleEffect(x: lens == .front ? -1 : 1, y: 1)
            .overlay {
                GeometryReader { geo in
                    let zone = DeskSurface.zone
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.white, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                        .shadow(radius: 2)
                        .frame(width: zone.width * geo.size.width, height: zone.height * geo.size.height)
                        .position(x: zone.midX * geo.size.width, y: zone.midY * geo.size.height)
                    ForEach(frame.tips.indices, id: \.self) { i in
                        if let p = frame.tips[i] {
                            let state = frame.calibration.fingers.isEmpty ? DeskFinger.State.unknown : frame.calibration.fingers[i].state
                            Text(i == 0 ? "I" : "M")
                                .font(.caption.bold())
                                .foregroundStyle(.black)
                                .frame(width: 22, height: 22)
                                .background(color(state), in: Circle())
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                                .position(x: (lens == .front ? 1 - p.x : p.x) * geo.size.width,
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
                        Text("Depth change \(Int(delta.rounded())) mm · Calibrated lift \(Int(finger.separation.rounded())) mm")
                            .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Keep this fingertip visible inside the box.").font(.caption)
                    }
                }
                Text("Hover, then tap 10 times. Each hit is a detected hover-to-touch transition. Depth change is relative to rest along the camera axis.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    Button("Clear Hits") { camera?.perform(.clearCounts) }
                    Spacer()
                    Button("Recalibrate") { camera?.perform(.reset) }
                }
            } else {
                let step = lab.step
                if let problem = lab.problem {
                    Text(message(problem)).font(.footnote).foregroundStyle(.orange)
                }
                switch step {
                case .desk:
                    Text("1 of 3 · Empty desk").font(.headline)
                    Text("Fill the dashed box with the desk. Move your hand out of view.")
                case .rest:
                    Text("2 of 3 · Touch").font(.headline)
                    Text("Rest both fingertips inside the box, slightly apart. Keep both markers visible.")
                case .hover:
                    Text("3 of 3 · Hover").font(.headline)
                    Text("Raise both fingers about 1–2 cm. Keep the same hand angle and hold still.")
                case .test: EmptyView()
                }
                HStack {
                    Button("Measure") { camera?.perform(.measure) }
                        .buttonStyle(.borderedProminent)
                        .disabled(lab.collecting || (step != .desk && !frame.tips.allSatisfy { point in
                            point.map { DeskSurface.zone.contains($0) } ?? false
                        }))
                    if step != .desk {
                        Button("Start Over") { camera?.perform(.reset) }
                    }
                }
                if lab.collecting {
                    ProgressView(value: lab.progress)
                } else if let surface = lab.surface {
                    Text("Desk distance ≈ \(Int(surface.distance)) mm").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func message(_ problem: DeskCalibration.Problem) -> String {
        switch problem {
        case .handInFrame: String(localized: "Hand in view. Clear the frame and retry.")
        case .unstableDesk: String(localized: "Depth was unstable. Try a closer, more overhead angle on a matte desk.")
        case .missingTips: String(localized: "Lost a fingertip. Separate your fingers and retry.")
        case .unclearContact: String(localized: "Couldn’t distinguish touch from hover. Repeat both poses with a clearer lift.")
        case .moved: String(localized: "Desk depth changed. Measure the empty desk again.")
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
                    failure = String(localized: "The camera stopped delivering depth. Check the lens and try again.")
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        do {
            for try await next in capture.start(lens: lens, orientation: orientation) {
                guard runID == id, !Task.isCancelled else { return }
                frame = next
            }
        } catch {
            guard runID == id else { return }
            stop()
            if case DeskCamera.Failure.unsupported = error {
                failure = String(localized: "This camera doesn’t support the required depth format. Try the other camera.")
            } else {
                failure = String(localized: "Couldn’t start the depth camera. Close other camera apps and retry.")
            }
        }
    }
}
