import AppKit
import XCTest
@testable import MolanziApp
@testable import MolanziCore
@testable import MolanziVoice

@MainActor
final class DictationDisplayTests: XCTestCase {
    func testWordChangesKeepOrderAndRebuildBothTexts() {
        for (old, new) in [("um hello jack world", "Hello jack, world"), ("a b c", "a b c"), ("", "new"), ("old", ""), ("a a b", "b a a")] {
            let changes = WordChange.between(old, new)
            let before = changes.compactMap { change -> String? in if case .added = change { return nil }; return word(change) }
            let after = changes.compactMap { change -> String? in if case .removed = change { return nil }; return word(change) }
            XCTAssertEqual(before.joined(separator: " "), old)
            XCTAssertEqual(after.joined(separator: " "), new)
        }
        XCTAssertEqual(WordChange.between("um hi", "hi"), [.removed("um"), .same("hi")])
    }
    private func word(_ change: WordChange) -> String {
        switch change { case .same(let word), .removed(let word), .added(let word): return word }
    }

    func testOverlayStaysOnlyAsLongAsNeeded() {
        XCTAssertNil(DictationOverlay.remains(.recording))
        XCTAssertNil(DictationOverlay.remains(.correcting))
        XCTAssertEqual(DictationOverlay.remains(.cancelled), 0)
        XCTAssertGreaterThan(DictationOverlay.remains(.failed("x"))!, DictationOverlay.remains(.finished)!)
    }

    func testLayerStatusNamesTheEffectiveActions() throws {
        var controls = (0..<6).map { ControlActionMap(index: $0, press: [KeyEntry(code: 0x04)]) }
        controls[0].pressAction = .momentaryLayer(2)
        let map = HostKeymap(controls: controls, layers: [HostLayer(id: 2, controls: [ControlActionMap(index: 1, press: [KeyEntry(code: 0x05)])])])
        let label: (HostAction?) -> String = { action in
            if case .keyboard(let entries)? = action { return entries.map { String($0.code) }.joined() }
            return "layer"
        }
        XCTAssertNil(LayerStatus.make([], keymap: map, label: label))
        let status = try XCTUnwrap(LayerStatus.make([2], keymap: map, label: label))
        XCTAssertEqual(status.layer, 2)
        XCTAssertEqual(status.rows.count, 6)
        XCTAssertEqual(status.rows[1], .init(id: 1, name: "Key 2", label: "5", extra: [], own: true))
        XCTAssertEqual(status.rows[2], .init(id: 2, name: "Key 3", label: "4", extra: [], own: false))
        XCTAssertEqual(Set(status.rows.map(\.name)).count, 6)
    }

    func testEnteringALayerIsReportedOnce() {
        let monitor = LayerMonitor()
        var entered: [Int] = []
        monitor.onEnter = { entered.append($0) }
        for layer in [1, 1, nil, 2, 3, 2, nil, 1] as [Int?] { monitor.update(layer.map { LayerStatus(layer: $0, rows: []) }) }
        XCTAssertEqual(entered, [1, 2, 3, 2, 1])
    }

    func testLayerSoundsTapOncePerLayerNumber() async throws {
        var taps = 0
        let sounds = LayerSounds { taps += 1 }
        sounds.play(3)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(taps, 3)
        sounds.play(3)
        sounds.play(1)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertLessThanOrEqual(taps, 5)
    }

    func testTraceShowsWhereTheTimeWent() {
        let live: [DictationStep] = [
            .init(at: 0, kind: .recording), .init(at: 0.4, kind: .connected), .init(at: 0.9, kind: .hearing, text: "Please"),
            .init(at: 2, kind: .released), .init(at: 2.2, kind: .sentAudio), .init(at: 2.8, kind: .transcript, text: "Please do"),
            .init(at: 2.8, kind: .sentText), .init(at: 4, kind: .correcting, text: "Please"), .init(at: 4.4, kind: .corrected, text: "Please do."),
            .init(at: 4.5, kind: .delivered)]
        let spans = TraceSpan.make(live)
        XCTAssertEqual(spans.map(\.lane), [.audio, .speech, .text, .delivery])
        XCTAssertEqual(spans.map(\.start), [0, 0, 2.8, 4.4])
        XCTAssertEqual(spans.map(\.output), [0, 0.9, 4, 4.4])
        XCTAssertEqual(spans.map(\.end), [2, 2.8, 4.4, 4.5])
        XCTAssertFalse(spans.contains(where: \.failed))
        XCTAssertEqual(TraceGrowth.points(live).map(\.count), [0, 6, 9, 0, 6, 10])
        let failed: [DictationStep] = [.init(at: 0, kind: .recording), .init(at: 1, kind: .released), .init(at: 1.1, kind: .sentAudio), .init(at: 3, kind: .failed)]
        XCTAssertEqual(TraceSpan.make(failed).last, TraceSpan(lane: .speech, start: 1.1, output: nil, end: 3, failed: true))
        XCTAssertEqual(TraceGrowth.points(failed), [])
        XCTAssertEqual(TraceSpan.make([]), [])
    }

    func testNewestWordsStayVisible() {
        XCTAssertEqual(DictationProgressView.tail("short"), "short")
        XCTAssertTrue(DictationProgressView.tail(String(repeating: "a", count: 900) + "end").hasSuffix("end"))
    }
}
