import AVFoundation
import CoreImage
import CoreMotion
import UIKit
import Vision

struct DeskFrame: Sendable {
    let image: CGImage
    let tips: [CGPoint?]
    let readings: [DeskReading]
    let calibration: DeskCalibration
    let timestamp: TimeInterval
}

// All mutable state, including the AVCaptureSession and Vision request,
// lives on one queue. Only the newest processed frame crosses to SwiftUI.
final class DeskCamera: NSObject, AVCaptureDataOutputSynchronizerDelegate, @unchecked Sendable {
    enum Failure: Error { case unsupported, unavailable }
    enum Action { case measure, reset, clearCounts }

    private let queue = DispatchQueue(label: "moonlid.desk.camera", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let request = VNDetectHumanHandPoseRequest()
    private let motion = CMMotionManager()
    private var portrait = false
    private let video = AVCaptureVideoDataOutput()
    private let depth = AVCaptureDepthDataOutput()
    private let session = AVCaptureSession()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var calibration = DeskCalibration()
    private var projection: DeskProjection?
    private var fieldOfView: Double = 0
    private var invertedHand = false
    private let stream = AsyncThrowingStream<DeskFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func start(orientation: UIInterfaceOrientation) -> AsyncThrowingStream<DeskFrame, Error> {
        queue.async {
            do {
                try self.configure(orientation: orientation)
                if self.motion.isDeviceMotionAvailable {
                    self.motion.deviceMotionUpdateInterval = 1.0 / 30
                    self.motion.startDeviceMotionUpdates()
                }
                self.session.startRunning()
                if !self.session.isRunning { throw Failure.unavailable }
            } catch {
                self.motion.stopDeviceMotionUpdates()
                self.stream.continuation.finish(throwing: error)
            }
        }
        return stream.stream
    }

    func stop() {
        queue.async {
            self.motion.stopDeviceMotionUpdates()
            self.synchronizer?.setDelegate(nil, queue: nil)
            self.session.stopRunning()
            self.stream.continuation.finish()
        }
    }

    func perform(_ action: Action) {
        queue.async {
            switch action {
            case .measure: self.calibration.capture()
            case .reset: self.calibration = DeskCalibration()
            case .clearCounts: self.calibration.resetCounts()
            }
        }
    }

    private func configure(orientation: UIInterfaceOrientation) throws {
        portrait = orientation == .portrait
        guard let device = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) else {
            throw Failure.unsupported
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = false
        guard session.canAddInput(input) else { throw Failure.unavailable }
        session.addInput(input)

        // Prefer a modest video resolution with native metric depth. No
        // stereo disparity fallback that could claim false contact.
        func width(_ f: AVCaptureDevice.Format) -> Int32 { f.formatDescription.dimensions.width }
        let candidates = device.formats.filter { !$0.supportedDepthDataFormats.isEmpty }
            .sorted { abs(width($0) - 1280) < abs(width($1) - 1280) }
        var pair: (AVCaptureDevice.Format, AVCaptureDevice.Format)?
        for format in candidates {
            let metric = format.supportedDepthDataFormats.filter {
                let type = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DepthFloat32
            }
            if let best = metric.max(by: { width($0) < width($1) }) {
                pair = (format, best)
                break
            }
        }
        guard let (format, depthFormat) = pair else { throw Failure.unsupported }
        try device.lockForConfiguration()
        device.activeFormat = format
        device.activeDepthDataFormat = depthFormat
        fieldOfView = Double(format.videoFieldOfView) * .pi / 180
        device.unlockForConfiguration()

        video.alwaysDiscardsLateVideoFrames = true
        depth.alwaysDiscardsLateDepthData = true
        depth.isFilteringEnabled = false
        for output in [video as AVCaptureOutput, depth] {
            guard session.canAddOutput(output) else { throw Failure.unavailable }
            session.addOutput(output)
        }
        guard let rgb = video.connection(with: .video), let map = depth.connection(with: .depthData) else {
            throw Failure.unavailable
        }
        // Rotate both buffers upstream to give Vision, depth lookup and the
        // preview exactly the same pixel axes. Mirror only the final UI.
        for connection in [rgb, map] {
            connection.isEnabled = true
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            guard connection.isVideoOrientationSupported else { throw Failure.unsupported }
            switch orientation {
            case .landscapeRight: connection.videoOrientation = .landscapeRight
            case .landscapeLeft: connection.videoOrientation = .landscapeLeft
            case .portraitUpsideDown: connection.videoOrientation = .portraitUpsideDown
            default: connection.videoOrientation = .portrait
            }
        }
        if rgb.isVideoStabilizationSupported { rgb.preferredVideoStabilizationMode = .off }
        request.maximumHandCount = 1
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depth])
        sync.setDelegate(self, queue: queue)
        synchronizer = sync
    }

    private func projection(for data: AVDepthData, width: Int, height: Int) -> DeskProjection {
        if let projection { return projection }
        if let camera = data.cameraCalibrationData {
            let size = camera.intrinsicMatrixReferenceDimensions
            let k = camera.intrinsicMatrix.columns
            if size.width > 0, size.height > 0, k.0.x > 0, k.1.y > 0,
               abs((size.width / size.height) / (Double(width) / Double(height)) - 1) < 0.02 {
                let table = camera.inverseLensDistortionLookupTable?.withUnsafeBytes {
                    Array($0.bindMemory(to: Float.self))
                }
                return DeskProjection(size: size, focal: CGPoint(x: CGFloat(k.0.x), y: CGFloat(k.1.y)),
                                      principal: CGPoint(x: CGFloat(k.2.x), y: CGFloat(k.2.y)),
                                      distortionCenter: camera.lensDistortionCenter, rectification: table ?? [])
            }
        }
        // Some devices omit calibration or return landscape intrinsics
        // with portrait depth. The format FOV spans the long sensor axis.
        let f = Double(max(width, height)) / (2 * tan(fieldOfView / 2))
        return DeskProjection(size: CGSize(width: width, height: height), focal: CGPoint(x: f, y: f),
                              principal: CGPoint(x: Double(width) / 2, y: Double(height) / 2))
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        autoreleasepool {
            guard let rgb = collection.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
                  !rgb.sampleBufferWasDropped,
                  let pixels = CMSampleBufferGetImageBuffer(rgb.sampleBuffer) else { return }
            // Across the desk the fingers can point down in the preview.
            // Remember the working orientation and retry the opposite one
            // only when Vision loses both tips during hand tracking.
            func detect(inverted: Bool) throws -> [Pad] {
                let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: inverted ? .down : .up)
                try handler.perform([request])
                let hand = request.results?.first
                return [pad(hand, .indexTip, .indexDIP, .indexMCP, inverted),
                        pad(hand, .middleTip, .middleDIP, .middleMCP, inverted)]
            }
            guard var pads = try? detect(inverted: invertedHand) else { return }
            if pads.allSatisfy({ $0.points.isEmpty }),
               let other = try? detect(inverted: !invertedHand), other.contains(where: { !$0.points.isEmpty }) {
                invertedHand.toggle()
                pads = other
            }
            let tips = pads.map { $0.points.isEmpty ? nil : $0.points[1] }
            let time = CMTimeGetSeconds(rgb.sampleBuffer.presentationTimeStamp)
            let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
            let gravity = motion.deviceMotion.map { SIMD3($0.gravity.x, $0.gravity.y, $0.gravity.z) }
            var readings = pads.map { pad -> DeskReading in
                guard let base = pad.base, !pad.points.isEmpty else { return DeskReading() }
                return DeskReading(pose: DeskReading.pose(tip: pad.points[1], base: base, size: size))
            }
            // Video drives the preview and pose calibration even on frames
            // where TrueDepth returns no matching data.
            if portrait, let gravity,
               let map = collection.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData,
               !map.depthDataWasDropped {
                addHeights(to: &readings, pads: pads, data: map.depthData, gravity: gravity)
            }
            calibration.process(readings, gravity: gravity, time: time)
            let source = CIImage(cvPixelBuffer: pixels)
            guard let image = context.createCGImage(source, from: source.extent) else { return }
            stream.continuation.yield(DeskFrame(image: image, tips: tips, readings: readings,
                                               calibration: calibration, timestamp: CACurrentMediaTime()))
        }
    }

    private func addHeights(to readings: inout [DeskReading], pads: [Pad], data: AVDepthData,
                            gravity: SIMD3<Double>) {
        let buffer = data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let values = base.assumingMemoryBound(to: Float.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<Float>.stride
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        // A median patch rejects depth holes and stray edge pixels.
        func depthMM(_ point: CGPoint) -> Double? {
            let x = Int(point.x * CGFloat(width)), y = Int(point.y * CGFloat(height))
            guard x > 0, x < width - 1, y > 0, y < height - 1 else { return nil }
            var samples = [Float]()
            for row in (y-1)...(y+1) {
                for col in (x-1)...(x+1) {
                    let value = values[row * stride + col]
                    if value.isFinite && value > 0 { samples.append(value) }
                }
            }
            guard samples.count >= 5 else { return nil }
            samples.sort()
            return Double(samples[samples.count / 2]) * 1000
        }
        let geometry = projection(for: data, width: width, height: height)
        projection = geometry
        for i in pads.indices {
            let heights = pads[i].points.compactMap { point -> Double? in
                guard let z = depthMM(point) else { return nil }
                return DeskReading.height(at: point, depth: z, projection: geometry, gravity: gravity)
            }.sorted()
            if heights.count >= 2 { readings[i].height = heights[heights.count / 2] }
        }
    }

    private struct Pad {
        var points: [CGPoint] = []
        var base: CGPoint?
    }

    private func pad(_ hand: VNHumanHandPoseObservation?, _ tip: VNHumanHandPoseObservation.JointName,
                     _ joint: VNHumanHandPoseObservation.JointName, _ base: VNHumanHandPoseObservation.JointName,
                     _ inverted: Bool) -> Pad {
        guard let hand, let p = try? hand.recognizedPoint(tip), p.confidence >= 0.5,
              let q = try? hand.recognizedPoint(joint), q.confidence >= 0.4 else { return Pad() }
        func oriented(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            inverted ? CGPoint(x: 1 - x, y: y) : CGPoint(x: x, y: 1 - y)
        }
        var pad = Pad(points: [CGFloat(0.12), 0.25, 0.38].map { t in
            oriented(p.x + t * (q.x - p.x), p.y + t * (q.y - p.y))
        })
        if let knuckle = try? hand.recognizedPoint(base), knuckle.confidence >= 0.35 {
            pad.base = oriented(knuckle.x, knuckle.y)
        }
        return pad
    }
}
