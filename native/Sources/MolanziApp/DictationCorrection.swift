import AppKit
import ApplicationServices
import MolanziCore
import MolanziVoice
import SwiftUI

/// The newest finished dictation, open for correction.
@MainActor
final class LastDictationCorrection: ObservableObject {
    enum Outcome: Equatable {
        case unchanged
        /// The transcript now holds this text, and the lesson was learned from it.
        case saved(String, DictationFixes.Lesson)
    }
    let record: DictationRecord?
    @Published var text: String
    private let history: DictationHistory
    private let fixes: DictationFixes

    init(history: DictationHistory, fixes: DictationFixes) {
        history.load()
        self.history = history
        self.fixes = fixes
        record = history.lastFinished
        text = record?.text ?? ""
    }

    /// When the dictation was made and the app its text went to.
    var detail: String {
        guard let record else { return "" }
        let time = Calendar.current.isDateInToday(record.date)
            ? record.date.formatted(date: .omitted, time: .shortened) : record.date.formatted(date: .abbreviated, time: .shortened)
        guard let app = record.pasted?.applicationName, !app.isEmpty else { return time }
        return time + " · " + app
    }

    /// Learns from the correction exactly as editing the transcript in the History tab does.
    func save() -> Outcome {
        guard let record, let lesson = history.correct(record.id, text: text, fixes: fixes),
              let saved = history.records.first(where: { $0.id == record.id })?.text else { return .unchanged }
        return .saved(saved, lesson)
    }
}

/// Forwards a dictation and notes where its text was pasted, together with the element that had the focus.
final class PasteRecordingJob: DictationJob, @unchecked Sendable {
    private let job: VoiceJob
    private let onPaste: @Sendable (UUID, DictationPaste, FocusedElement?) -> Void

    init(_ job: VoiceJob, onPaste: @escaping @Sendable (UUID, DictationPaste, FocusedElement?) -> Void) {
        self.job = job
        self.onPaste = onPaste
    }

    var state: DictationState { job.state }
    var warning: String? { job.warning }
    func finish() { job.finish() }
    func cancel() { job.cancel() }
    func delivered(_ note: String) { job.delivered(note) }
    func pasted(_ paste: DictationPaste) {
        guard let id = job.result?.id else { return }
        var paste = paste
        let element = AccessibilityFocus.focusedElement(of: paste.processID)
        paste.elementRole = element.flatMap(AccessibilityFocus.role)
        onPaste(id, paste, element.map(FocusedElement.init))
    }
}

/// An accessibility element passed between threads; it is only compared, never changed.
struct FocusedElement: @unchecked Sendable {
    let element: AXUIElement
}

/// A floating panel near the caret that corrects the last dictation. It takes the keyboard without activating
/// Molanzi, so the app in front stays active, and gives the focus back as soon as it closes.
@MainActor
final class DictationCorrectionPanel {
    private final class Panel: NSPanel {
        var onReturn: (() -> Void)?
        var onCancel: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { onCancel?() }
        override func keyDown(with event: NSEvent) {
            if [36, 76].contains(event.keyCode), let onReturn { onReturn() } else { super.keyDown(with: event) }
        }
    }
    static let width: CGFloat = 460
    private let history: DictationHistory
    private let fixes: DictationFixes
    private var panel: Panel?
    private var request: DictationEditRequest?
    private var previous: NSRunningApplication?
    private var hide: Task<Void, Never>?
    /// The elements that dictations pasted into, while Molanzi runs.
    private var elements: [UUID: AXUIElement] = [:]

    init(history: DictationHistory, fixes: DictationFixes) {
        self.history = history
        self.fixes = fixes
    }

    func remember(_ id: UUID, element: FocusedElement?) {
        elements[id] = element?.element
        // Only the newest dictations can still be at a caret.
        let recent = Set(history.records.prefix(20).map(\.id)).union([id])
        elements = elements.filter { recent.contains($0.key) }
    }

    func open(_ request: DictationEditRequest) {
        self.request?.answer(.done)
        self.request = request
        hide?.cancel()
        let front = NSWorkspace.shared.frontmostApplication
        previous = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        let caret = previous.flatMap { AccessibilityFocus.focusedElement(of: $0.processIdentifier) }.flatMap(AccessibilityFocus.caretRect)
        let correction = LastDictationCorrection(history: history, fixes: fixes)
        let panel = self.panel ?? makePanel()
        panel.onReturn = correction.record == nil ? { [weak self] in self?.finish(.done) } : nil
        panel.onCancel = { [weak self] in self?.finish(.done) }
        show(DictationCorrectionView(correction: correction, save: { [weak self] in self?.save(correction) },
                                     cancel: { [weak self] in self?.finish(.done) }), in: panel)
        place(panel, near: caret)
        panel.makeKeyAndOrderFront(nil)
        request.whenCancelled { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.dismiss(request) } } }
    }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 200),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        self.panel = panel
        return panel
    }

    private func show(_ view: some View, in panel: Panel) {
        let hosting = NSHostingView(rootView: view)
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
    }

    /// Below the caret, or above it near the bottom of the screen; the mouse stands in when the caret is unknown.
    private func place(_ panel: NSPanel, near caret: NSRect?) {
        let anchor = caret ?? NSRect(origin: NSEvent.mouseLocation, size: .zero)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }
        guard let area = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let size = panel.frame.size
        guard screen != nil else {
            panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
            return
        }
        var y = anchor.minY - 8 - size.height
        if y < area.minY { y = anchor.maxY + 8 }
        let x = min(max(anchor.minX - 16, area.minX + 8), area.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: min(max(y, area.minY + 8), area.maxY - size.height - 8)))
    }

    private func save(_ correction: LastDictationCorrection) {
        guard let request, let record = correction.record, case .saved(let text, _) = correction.save() else { finish(.done); return }
        close()
        // The app in front gets its focus back before the caret is read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated { self?.replace(record, with: text, request: request) }
        }
    }

    private func replace(_ record: DictationRecord, with text: String, request: DictationEditRequest) {
        let front = NSWorkspace.shared.frontmostApplication
        let element = front.flatMap { AccessibilityFocus.focusedElement(of: $0.processIdentifier) }
        let stored = elements[record.id]
        let focus = DictationReplacement.Focus(
            process: front?.processIdentifier, bundleIdentifier: front?.bundleIdentifier,
            sameElement: stored.flatMap { stored in element.map { CFEqual(stored, $0) } },
            value: element.flatMap(AccessibilityFocus.value), selection: element.flatMap(AccessibilityFocus.selection),
            canSelect: element.map(AccessibilityFocus.canSelect) ?? false)
        var answer = DictationEditRequest.Answer.done
        switch DictationReplacement.decide(record.pasted, focus) {
        case .copy: break
        case .selectWithKeys(let count): answer = .replace(text, selectingBack: count)
        case .selectRange(let location, let length):
            // The text before the caret was checked already; keys select it when the app refuses the range.
            let count = record.pasted?.text.count ?? 0
            if element.map({ AccessibilityFocus.select($0, location: location, length: length) }) == true {
                answer = .replace(text, selectingBack: 0)
            } else if count <= DictationReplacement.maximumKeySelection {
                answer = .replace(text, selectingBack: count)
            }
        }
        if case .replace = answer, request.answer(answer), var paste = record.pasted {
            paste.text = text
            history.setPasted(record.id, paste)
            return
        }
        request.answer(.done)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notify("Corrected text copied to the clipboard")
    }

    /// Ends the edit without typing anything.
    private func finish(_ answer: DictationEditRequest.Answer) {
        request?.answer(answer)
        request = nil
        close()
    }

    private func dismiss(_ cancelled: DictationEditRequest) {
        guard request === cancelled else { return }
        request = nil
        close()
    }

    private func close() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        request = nil
        if let previous, !previous.isActive { previous.activate() }
    }

    /// A short note in the same panel, which does not take the keyboard.
    private func notify(_ message: String) {
        let panel = self.panel ?? makePanel()
        panel.onReturn = nil
        panel.onCancel = nil
        show(DictationCorrectionNotice(message: message), in: panel)
        place(panel, near: nil)
        panel.orderFrontRegardless()
        hide?.cancel()
        hide = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self?.request == nil else { return }
            self?.panel?.orderOut(nil)
        }
    }
}

private struct DictationPanelBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .background(Color(white: 0.1).opacity(0.94), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.14), lineWidth: 1))
            .environment(\.colorScheme, .dark)
    }
}

struct DictationCorrectionView: View {
    @ObservedObject var correction: LastDictationCorrection
    let save: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "text.cursor").foregroundStyle(Palette.accent).accessibilityHidden(true)
                Text("Edit last dictation").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                Text(correction.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if correction.record == nil {
                Text("No dictation yet. The text of your next dictation can be corrected here.")
                    .font(.system(size: 14)).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                Text("Esc or Return closes").font(.caption).foregroundStyle(.secondary)
            } else {
                CorrectionTextView(text: $correction.text, save: save, cancel: cancel)
                    .frame(height: Self.height(correction.text))
                    .padding(8)
                    .background(Palette.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.12), lineWidth: 1))
                Text("Return saves · Shift+Return adds a line · Esc cancels").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: DictationCorrectionPanel.width - 32)
        .modifier(DictationPanelBackground())
    }

    /// Room for the whole text, up to ten lines.
    static func height(_ text: String) -> CGFloat {
        let lines = text.components(separatedBy: "\n").reduce(0) { $0 + max(1, Int(ceil(Double($1.count) / 52))) }
        return CGFloat(min(10, max(2, lines))) * 20
    }
}

private struct DictationCorrectionNotice: View {
    let message: String
    var body: some View {
        Label(message, systemImage: "doc.on.clipboard")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
            .modifier(DictationPanelBackground())
    }
}

/// A plain text view where Return saves, Shift+Return adds a line, and Esc cancels.
private struct CorrectionTextView: NSViewRepresentable {
    @Binding var text: String
    let save: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = scroll.documentView as! NSTextView
        view.delegate = context.coordinator
        view.string = text
        view.font = .systemFont(ofSize: 15)
        view.textColor = .white
        view.insertionPointColor = .white
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CorrectionTextView
        init(_ parent: CorrectionTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.save()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.cancel()
                return true
            default:
                return false
            }
        }
    }
}
