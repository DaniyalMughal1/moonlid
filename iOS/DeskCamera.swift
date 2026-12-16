import AVFoundation
import CoreImage
import UIKit
import Vision

struct DeskFrame: Sendable {
    let image: CGImage
    let tips: [CGPoint?]
    let calibration: DeskCalibration
    let timestamp: TimeInterval
}

// All mutable state, including the AVCaptureSession and Vision request,
// lives on one queue. Only the newest processed frame crosses to SwiftUI.
final class DeskCamera: NSObject, AVCaptureDataOutputSynchronizerDelegate, @unchecked Sendable {
    enum Lens: CaseIterable { case front, rear }
    enum Failure: Error { case unsupported, unavailable }
    enum Action { case measure, reset, clearCounts }

    private let queue = DispatchQueue(label: "moonlid.desk.camera", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let request = VNDetectHumanHandPoseRequest()
    private let video = AVCaptureVideoDataOutput()
    private let depth = AVCaptureDepthDataOutput()
    private let session = AVCaptureSession()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var calibration = DeskCalibration()
    private let stream = AsyncThrowingStream<DeskFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func start(lens: Lens, orientation: UIInterfaceOrientation) -> AsyncThrowingStream<DeskFrame, Error> {
        queue.async {
            do {
                try self.configure(lens: lens, orientation: orientation)
                self.session.startRunning()
                if !self.session.isRunning { throw Failure.unavailable }
            } catch {
                self.stream.continuation.finish(throwing: error)
            }
        }
        return stream.stream
    }

    func stop() {
        queue.async {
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

    private func configure(lens: Lens, orientation: UIInterfaceOrientation) throws {
        let front = lens == .front
        guard let device = AVCaptureDevice.default(front ? .builtInTrueDepthCamera : .builtInLiDARDepthCamera,
                                                   for: .video, position: front ? .front : .back) else {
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
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [depth, video])
        sync.setDelegate(self, queue: queue)
        synchronizer = sync
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        autoreleasepool {
            guard let rgb = collection.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
                  let map = collection.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData,
                  !rgb.sampleBufferWasDropped, !map.depthDataWasDropped,
                  let pixels = CMSampleBufferGetImageBuffer(rgb.sampleBuffer) else { return }
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
            do { try handler.perform([request]) } catch { return }
            let hand = request.results?.first
            let tips = [tip(hand, .indexTip, .indexDIP), tip(hand, .middleTip, .middleDIP)]
            let time = CMTimeGetSeconds(rgb.sampleBuffer.presentationTimeStamp)
            let buffer = map.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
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
            let grid = DeskSurface.grid.map { depthMM($0) ?? .nan }
            let readings = tips.map { point -> Double? in
                guard let point, let desk = calibration.surface?.depth(at: point),
                      let finger = depthMM(point) else { return nil }
                return desk - finger
            }
            calibration.process(grid: grid, handPresent: hand != nil, readings: readings, time: time)
            let source = CIImage(cvPixelBuffer: pixels)
            guard let image = context.createCGImage(source, from: source.extent) else { return }
            stream.continuation.yield(DeskFrame(image: image, tips: tips, calibration: calibration,
                                               timestamp: CACurrentMediaTime()))
        }
    }

    private func tip(_ hand: VNHumanHandPoseObservation?, _ tip: VNHumanHandPoseObservation.JointName,
                     _ joint: VNHumanHandPoseObservation.JointName) -> CGPoint? {
        guard let hand, let p = try? hand.recognizedPoint(tip), p.confidence >= 0.5,
              let q = try? hand.recognizedPoint(joint), q.confidence >= 0.4 else { return nil }
        // Sample slightly inwards from the silhouette, toward the first joint.
        return CGPoint(x: p.x * 0.8 + q.x * 0.2, y: 1 - (p.y * 0.8 + q.y * 0.2))
    }
}
