import Foundation
import QuillObjC
import XCTest
@testable import quill

/// Regressions for 2026-11-16: recording start failed with no error while the
/// call's microphone was a headset macOS did not report as the default input.
final class RecordingStatusTests: XCTestCase {
    func testObjectiveCExceptionBecomesSwiftError() {
        XCTAssertThrowsError(try QuillExceptionCatcher.perform {
            NSException(name: .internalInconsistencyException, reason: "format mismatch").raise()
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("format mismatch"))
        }
        XCTAssertNoThrow(try QuillExceptionCatcher.perform {})
    }

    func testRecordsHeadsetMicThatAnotherAppIsUsing() {
        let builtIn = InputDevices.Candidate(id: 92, isBluetooth: false, usedByOtherProcess: true)
        let airPods = InputDevices.Candidate(id: 137, isBluetooth: true, usedByOtherProcess: true)
        let virtual = InputDevices.Candidate(id: 107, isBluetooth: false, usedByOtherProcess: true)

        // Zoom opened the AirPods mic although the default input is built-in.
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: [builtIn, airPods]), 137)
        // Nobody uses a headset mic: stay on the default input.
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: [virtual]), 92)
        XCTAssertEqual(InputDevices.choose(defaultInput: 92, candidates: []), 92)
        XCTAssertNil(InputDevices.choose(defaultInput: nil, candidates: [virtual]))
    }

    func testMenuLinesShowDeviceDurationAndNoAudio() {
        XCTAssertEqual(
            TrackStatus(device: "AirPods Pro", captured: 754, live: true).line("Microphone"),
            "Microphone: ● AirPods Pro · 12:34"
        )
        XCTAssertEqual(
            TrackStatus(device: "AirPods Pro", captured: 7, live: false).line("Microphone"),
            "Microphone: no audio · AirPods Pro · 0:07"
        )
        XCTAssertEqual(
            TrackStatus(device: nil, captured: 3700, live: true).line("System audio"),
            "System audio: ● 1:01:40"
        )
        XCTAssertEqual(
            TrackStatus(device: nil, captured: 0, live: false).line("System audio"),
            "System audio: no audio · 0:00"
        )
    }
}
