import Foundation
import XCTest

/// Serious heat cuts the video work: 15 FPS and half the bitrate, whatever
/// the profile asked for. Lower limits keep their own reason.
final class StreamHeatLimitTests: XCTestCase {
    private let thirty = StreamingFPSPolicy.Result(fps: 30, reason: .requested)

    func testNominalAndFairLeaveTheRateAlone() {
        for heat: StreamingFPSPolicy.Heat in [.nominal, .fair] {
            XCTAssertEqual(StreamingFPSPolicy.applyingHeat(thirty, heat: heat), thirty)
            XCTAssertFalse(heat.limitsVideo)
        }
    }

    func testSeriousHeatCapsAt15WithTheThermalReason() {
        XCTAssertEqual(StreamingFPSPolicy.seriousHeatCapFPS, 15)
        let capped = StreamingFPSPolicy.applyingHeat(thirty, heat: .serious)
        XCTAssertEqual(capped, .init(fps: 15, reason: .thermal))
        let opted60 = StreamingFPSPolicy.applyingHeat(.init(fps: 60, reason: .receiverCapability), heat: .serious)
        XCTAssertEqual(opted60, .init(fps: 15, reason: .thermal), "an explicit 60 is cut too")
    }

    func testCriticalCapsLikeSerious() {
        XCTAssertEqual(StreamingFPSPolicy.applyingHeat(thirty, heat: .critical), .init(fps: 15, reason: .thermal))
        XCTAssertTrue(StreamingFPSPolicy.Heat.critical.limitsVideo)
    }

    func testALowerLimitKeepsItsOwnReason() {
        let user = StreamingFPSPolicy.Result(fps: 10, reason: .userCeiling)
        XCTAssertEqual(StreamingFPSPolicy.applyingHeat(user, heat: .serious), user)
        let atCap = StreamingFPSPolicy.Result(fps: 15, reason: .encoderThroughput)
        XCTAssertEqual(StreamingFPSPolicy.applyingHeat(atCap, heat: .serious), atCap)
    }

    func testBitrateHalvesOnlyWhileHot() {
        XCTAssertEqual(StreamingFPSPolicy.heatBitrate(18_000_000, heat: .nominal), 18_000_000)
        XCTAssertEqual(StreamingFPSPolicy.heatBitrate(18_000_000, heat: .fair), 18_000_000)
        XCTAssertEqual(StreamingFPSPolicy.heatBitrate(18_000_000, heat: .serious), 9_000_000)
        XCTAssertEqual(StreamingFPSPolicy.heatBitrate(18_000_000, heat: .critical), 9_000_000)
        XCTAssertEqual(StreamingFPSPolicy.heatBitrate(1, heat: .serious), 1, "never zero")
    }

    func testThermalStateMapping() {
        XCTAssertEqual(StreamingFPSPolicy.Heat(ProcessInfo.ThermalState.nominal), .nominal)
        XCTAssertEqual(StreamingFPSPolicy.Heat(ProcessInfo.ThermalState.fair), .fair)
        XCTAssertEqual(StreamingFPSPolicy.Heat(ProcessInfo.ThermalState.serious), .serious)
        XCTAssertEqual(StreamingFPSPolicy.Heat(ProcessInfo.ThermalState.critical), .critical)
        XCTAssertLessThan(StreamingFPSPolicy.Heat.fair, .serious)
    }
}
