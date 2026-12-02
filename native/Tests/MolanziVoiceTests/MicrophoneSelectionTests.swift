import XCTest
@testable import MolanziCore
@testable import MolanziVoice

final class MicrophoneSelectionTests: XCTestCase {
    private let desk = AudioInputDevice(id: 42, uid: "usb-desk", name: "Desk Mic")
    private let built = AudioInputDevice(id: 7, uid: "builtin", name: "MacBook Pro Microphone")

    func testNoChoiceUsesSystemDefaultWithoutNote() {
        let selection = MicrophoneSelection(nil, among: [desk, built])
        XCTAssertEqual(selection, .systemDefault)
        XCTAssertNil(selection.device)
        XCTAssertNil(selection.note)
    }

    func testConnectedChoiceIsFoundByUIDEvenWhenRenamed() {
        let selection = MicrophoneSelection(SavedMicrophone(uid: "usb-desk", name: "Old name"), among: [built, desk])
        XCTAssertEqual(selection.device, desk)
        XCTAssertNil(selection.note)
    }

    func testMissingChoiceFallsBackWithANote() {
        let saved = SavedMicrophone(uid: "usb-desk", name: "Desk Mic")
        let selection = MicrophoneSelection(saved, among: [built])
        XCTAssertEqual(selection, .missing(saved))
        XCTAssertNil(selection.device)
        XCTAssertEqual(selection.note, "The microphone Desk Mic is not connected, so the system default input was used.")
    }

    func testOptionsListDefaultThenDevicesByNameThenMissingChoice() {
        XCTAssertEqual(MicrophoneOption.list(saved: nil, devices: [built, desk]).map(\.title),
                       ["System default", "Desk Mic", "MacBook Pro Microphone"])
        let missing = SavedMicrophone(uid: "gone", name: "Headset")
        let options = MicrophoneOption.list(saved: missing, devices: [desk])
        XCTAssertEqual(options.map(\.title), ["System default", "Desk Mic", "Headset (not connected)"])
        XCTAssertEqual(options.map(\.id), ["", "usb-desk", "gone"])
        XCTAssertEqual(options.last?.microphone, missing)
        XCTAssertEqual(MicrophoneOption.list(saved: desk.saved, devices: [desk]).count, 2)
    }
}
