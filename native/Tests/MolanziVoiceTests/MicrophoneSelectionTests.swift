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

final class ChannelPickerTests: XCTestCase {
    private func tone(_ amplitude: Float, _ count: Int = 480) -> [Float] {
        (0..<count).map { amplitude * sin(Float($0) * 0.3) }
    }

    func testAMicrophoneInTheSecondSocketIsHeard() {
        var picker = ChannelPicker()
        let silent = [Float](repeating: 0, count: 480)
        // Socket 1 empty, socket 2 the microphone, sockets 3 and 4 the computer's playback.
        XCTAssertEqual(picker.mono([silent, tone(0.2), tone(0.9), tone(0.9)]), tone(0.2))
        XCTAssertEqual(picker.channel, 1)
    }

    func testTheChoiceHoldsUntilTheOtherChannelIsClearlyLouder() {
        var picker = ChannelPicker()
        XCTAssertEqual(picker.mono([tone(0.10), tone(0.15)]), tone(0.10))
        XCTAssertEqual(picker.channel, 0)
        XCTAssertEqual(picker.mono([tone(0.01), tone(0.2)]), tone(0.2))
        XCTAssertEqual(picker.channel, 1)
        // Equal stereo channels never flip.
        XCTAssertEqual(picker.mono([tone(0.3), tone(0.3)]), tone(0.3))
        XCTAssertEqual(picker.channel, 1)
    }

    func testOneChannelIsUsedAsItIs() {
        var picker = ChannelPicker()
        XCTAssertEqual(picker.mono([tone(0.4)]), tone(0.4))
        XCTAssertNil(picker.mono([]))
    }
}
