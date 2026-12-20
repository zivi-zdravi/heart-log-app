import XCTest

final class PhoneMotionTests: XCTestCase {
    private let m: Int64 = 60_000

    func testJoinsWalkAcrossShortStop() {
        let segs = [
            PhoneMotion.Segment(start: 0, end: 5 * m, moving: false),
            PhoneMotion.Segment(start: 5 * m, end: 15 * m, moving: true),
            PhoneMotion.Segment(start: 15 * m, end: 17 * m, moving: false),
            PhoneMotion.Segment(start: 17 * m, end: 30 * m, moving: true),
            PhoneMotion.Segment(start: 30 * m, end: 60 * m, moving: false),
        ]
        XCTAssertEqual(PhoneMotion.join(segs), [Metrics.Span(start: 5 * m, end: 30 * m)])
    }

    func testDropsShortWalksAndLongStops() {
        let segs = [
            PhoneMotion.Segment(start: 0, end: 6 * m, moving: true),
            PhoneMotion.Segment(start: 6 * m, end: 20 * m, moving: false),
            PhoneMotion.Segment(start: 20 * m, end: 26 * m, moving: true),
        ]
        XCTAssertEqual(PhoneMotion.join(segs), [])
    }

    func testStepRateCheck() {
        let span = Metrics.Span(start: 0, end: 30 * m)
        XCTAssertTrue(PhoneMotion.keep(span, steps: 2_900))
        XCTAssertFalse(PhoneMotion.keep(span, steps: 700))
        XCTAssertTrue(PhoneMotion.keep(span, steps: nil))
    }
}

final class StageTailTests: XCTestCase {
    private let m: Int64 = 60_000

    private func st(_ a: Int64, _ b: Int64, _ k: BandStage.Kind) -> BandStage { BandStage(start: a * m, end: b * m, kind: k) }

    func testTrimsStraySleepAfterLongWake() {
        let night = [st(0, 60, .light), st(60, 120, .deep), st(120, 300, .light),
                     st(300, 400, .wake), st(400, 410, .rem), st(410, 420, .wake)]
        let out = StageMath.trimTail(night)
        XCTAssertEqual(out, [st(0, 60, .light), st(60, 120, .deep), st(120, 300, .light), st(300, 315, .wake)])
        XCTAssertEqual(StageMath.night(out)?.end, 300 * m)
    }

    func testKeepsGoingBackToSleep() {
        let night = [st(0, 240, .light), st(240, 300, .wake), st(300, 420, .light), st(420, 425, .wake)]
        XCTAssertEqual(StageMath.trimTail(night), night)
    }
}
