import MolanziCore
import MolanziVoice
import SwiftUI

/// A saved key is shown as dots; the secret itself never reaches the field.
enum KeyMask {
    static let text = String(repeating: "•", count: 24)
    /// What the user typed, whether they replaced the dots or typed next to them.
    static func typed(_ value: String) -> String { value.replacingOccurrences(of: "•", with: "") }
}

struct DictationEditor: View {
    @ObservedObject var model: AppModel
    @Binding var preset: DictationPreset
    @StateObject private var tester = DictationTester()
    @StateObject private var microphones = MicrophoneList()
    @State private var keyText: [String: String] = [:]
    @State private var savedKeys: Set<String> = []
    @State private var keyVersion = 0
    @State private var keyError: String?
    @State private var terms = ""
    @State private var screenAllowed = ScreenPermission.granted
    @FocusState private var focusedKey: String?

    static func providerName(_ provider: VoiceProvider) -> String {
        switch provider {
        case .local: return "On this Mac"
        case .openAI: return "OpenAI"
        case .groq: return "Groq"
        case .google: return "Google Gemini"
        case .deepgram: return "Deepgram"
        case .elevenLabs: return "ElevenLabs"
        case .mistral: return "Mistral"
        case .anthropic: return "Anthropic"
        case .openRouter: return "OpenRouter"
        case .custom: return "Custom (OpenAI compatible)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            microphone
            Divider()
            speech
            Divider()
            dictionary
            Divider()
            cleanup
            Divider()
            output
            Divider()
            test
            if let keyError { Text(keyError).font(.callout).foregroundStyle(.orange) }
            caption(privacyNote + " " + screenNote + "Keys are stored in this Mac's Keychain and never written to profiles.")
        }
        .onAppear {
            terms = preset.dictionary.joined(separator: "\n")
            refreshKeys()
            model.localModels.refresh()
            microphones.start()
            screenAllowed = ScreenPermission.granted
        }
        // Coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            screenAllowed = ScreenPermission.granted
        }
        .onChange(of: preset.screenContext) { _, context in
            guard context == .textAndImage, preset.visionModel == nil else { return }
            preset.visionModel = Self.suggestedVisionModel(preset)
        }
        .onDisappear { tester.cancel() }
        .onChange(of: preset.baseURL) { _, _ in refreshKeys() }
        // A model belongs to one provider and cannot carry over.
        .onChange(of: preset.speechProvider) { _, provider in
            preset.speechModel = VoiceModelCatalog.suggestedSpeechModel(provider)
            refreshKeys()
        }
        .onChange(of: preset.textProvider) { _, provider in
            preset.textModel = provider == .local ? model.localModels.suggestedTextModel : ""
            refreshKeys()
        }
        .onChange(of: terms) { _, text in preset.dictionary = DictationPreset.terms(text) }
        .onChange(of: focusedKey) { old, _ in
            // Leaving a field that was only cleared brings the dots back.
            if let old, keyText[old]?.isEmpty == true { keyText[old] = nil }
        }
    }

    private var privacyNote: String {
        let textStays = preset.textProvider == nil || preset.textProvider == .local
        if preset.speechProvider == .local {
            return textStays ? "Audio and text stay on this Mac." : "Audio stays on this Mac. Text is sent to the cleanup provider."
        }
        return preset.textProvider == .local ? "Audio is sent to the speech provider. Cleanup runs on this Mac." : "Audio and text are sent to the selected providers."
    }

    private var screenNote: String {
        guard preset.usesScreenContext else { return "" }
        let text = preset.textProvider == .local ? "Text on screen is read on this Mac and stays here." : "Text on screen is sent to the text cleanup provider."
        guard preset.describesScreen else { return text + " " }
        return text + " A screenshot of the window is sent to " + (preset.visionModel.map { Self.providerName($0.provider) } ?? "the image provider") + ". "
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Microphone

    private var microphoneOptions: [MicrophoneOption] {
        MicrophoneOption.list(saved: preset.microphone, devices: microphones.devices)
    }

    /// Picked by UID, so a device whose name changed still shows as selected.
    private var microphoneChoice: Binding<String> {
        Binding(get: { preset.microphone?.uid ?? "" },
                set: { uid in preset.microphone = microphoneOptions.first { $0.id == uid }?.microphone })
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Microphone").font(.subheadline.bold())
            Picker("Microphone", selection: microphoneChoice) {
                ForEach(microphoneOptions) { Text($0.title).tag($0.id) }
            }.frame(width: 320, alignment: .leading)
            if let saved = preset.microphone, !microphones.devices.contains(where: { $0.uid == saved.uid }) {
                caption(saved.name + " is not connected. Until it is, this dictation records from the system default input.")
            }
        }
    }

    // MARK: Speech

    private var speech: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Speech to text").font(.subheadline.bold())
            Picker("Provider", selection: $preset.speechProvider) {
                ForEach(VoiceProvider.allCases.filter(\.supportsSpeech)) { Text(Self.providerName($0)).tag($0) }
            }.frame(width: 260, alignment: .leading)
            if preset.speechProvider == .local { LocalModelList(store: model.localModels, kind: .speech, selection: $preset.speechModel) }
            else { keyRow(preset.speechProvider) }
            // Without a key there are no models to choose from.
            if savedKeys.contains(preset.speechProvider.rawValue) {
                VoiceModelPicker(model: model, provider: preset.speechProvider, purpose: .speech,
                                 baseURL: "", keyVersion: keyVersion, selection: $preset.speechModel)
                if VoiceModelCatalog.isLive(preset.speechModel) {
                    caption("Transcribes while you speak, so the text is ready sooner. If the connection fails, the recording is sent to "
                        + Self.providerName(preset.speechProvider) + " again and transcribed normally, which is billed separately.")
                }
                formatting
            }
            caption("Languages: " + (SpokenLanguages.saved().isEmpty ? "" : SpokenLanguages.list(SpokenLanguages.saved()) + ". ") + languagesNote)
        }
    }

    @ViewBuilder private var formatting: some View {
        switch preset.speechProvider {
        case .google, .elevenLabs:
            Picker("Formatting", selection: $preset.smartFormatting) {
                Text("Smart").tag(true)
                Text("Verbatim").tag(false)
            }.pickerStyle(.segmented).frame(width: 280, alignment: .leading)
            caption(formattingNote)
        case .deepgram:
            Toggle("Smart formatting of dates, numbers, and punctuation", isOn: $preset.smartFormatting).toggleStyle(.checkbox)
        case .local, .openAI, .groq, .mistral, .anthropic, .openRouter, .custom: EmptyView()
        }
    }

    private var formattingNote: String {
        guard preset.smartFormatting else { return "Verbatim keeps every word as spoken." }
        if preset.speechProvider == .google {
            return "Smart removes filler words, applies your self-corrections, and fixes grammar and formatting."
        }
        return preset.speechModel == "scribe_v1" ? "Smart leaves out sound tags such as (laughter)."
            : "Smart removes filler words, false starts, and sound tags. Grammar is left to text cleanup."
    }

    private var languagesNote: String {
        let languages = SpokenLanguages.saved()
        guard !languages.isEmpty else { return "Any language: choose the languages you speak in Settings so the provider never picks another one." }
        let name = Self.providerName(preset.speechProvider)
        let cleanup = preset.textProvider == nil ? "" : " Text cleanup is told the same."
        if languages.count == 1 {
            switch preset.speechProvider {
            case .anthropic, .openRouter, .custom: return name + " does not take a language." + cleanup
            case .local where preset.speechModel == LocalModels.apple: return "macOS recognizes " + SpokenLanguages.name(languages[0]) + " when it supports it." + cleanup
            default: return name + " recognizes only " + SpokenLanguages.name(languages[0]) + "." + cleanup
            }
        }
        switch preset.speechProvider {
        case .google: return name + " recognizes only these languages." + cleanup
        case .deepgram where preset.speechModel.hasPrefix("nova-3") || preset.speechModel.hasPrefix("nova-2"):
            return name + " switches between languages as you speak." + cleanup
        case .openAI, .groq: return name + " is told these languages in its recognition prompt." + cleanup
        case .local where preset.speechModel == LocalModels.apple: return "macOS uses the first of these it supports." + cleanup
        default: return name + " takes only one language, so it detects among all of them; choose one to limit it." + cleanup
        }
    }

    // MARK: Dictionary

    private var dictionary: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Custom dictionary").font(.subheadline.bold())
                Spacer()
                caption("\(preset.dictionary.count) of \(DictationPreset.maximumTerms) terms")
            }
            editor($terms, height: 70, label: "Custom dictionary")
            caption("Names and terms, one per line or separated by commas. " + dictionaryNote)
            if !model.fixes.terms.isEmpty {
                caption("Also used, learned from your edits in History: " + model.fixes.terms.joined(separator: ", "))
            }
        }
    }

    private var dictionaryNote: String {
        let name = Self.providerName(preset.speechProvider)
        switch preset.speechProvider {
        case .local where preset.speechModel == LocalModels.apple: return "macOS receives them as hints; text cleanup corrects the spelling."
        case .local: return "Whisper and Qwen use them during recognition, and Parakeet TDT partly. Other local models rely on text cleanup."
        case .google, .deepgram: return name + " uses them during recognition."
        case .mistral: return name + " uses them during recognition, as single words."
        case .openAI, .groq: return name + " receives as many as fit in its short recognition prompt."
        case .elevenLabs where preset.speechModel == "scribe_v1":
            return "scribe_v1 does not receive them for recognition; text cleanup corrects the spelling."
        case .elevenLabs:
            let limit = preset.speechProvider != .local && VoiceModelCatalog.isLive(preset.speechModel) ? "the first 50 terms of " : "terms of "
            return name + " uses " + limit + "up to 5 words and 50 characters during recognition, and charges extra for a dictionary."
        case .anthropic, .openRouter, .custom:
            return name + " does not receive them for recognition; text cleanup corrects the spelling."
        }
    }

    // MARK: Cleanup

    private var cleanup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Text cleanup").font(.subheadline.bold())
            Picker("Provider", selection: $preset.textProvider) {
                Text("No cleanup").tag(VoiceProvider?.none)
                ForEach(VoiceProvider.allCases.filter(\.supportsText)) {
                    Text(Self.providerName($0)).tag(VoiceProvider?.some($0))
                }
            }.frame(width: 260, alignment: .leading)
            if let provider = preset.textProvider { cleanupDetails(provider) }
            translation
            screenContext
        }
    }

    // MARK: Screen context

    static func screenContextName(_ context: ScreenContext) -> String {
        switch context {
        case .off: return "Off"
        case .text: return "Text on screen"
        case .textAndImage: return "Text and image"
        }
    }

    /// The text model's own provider and model when it reads images, so the common case needs no choice.
    static func suggestedVisionModel(_ preset: DictationPreset) -> VisionModel {
        guard let provider = preset.textProvider, provider.supportsImages else { return VisionModel(provider: .openAI, model: "") }
        return VisionModel(provider: provider, model: VoiceModelCatalog.readsImages(preset.textModel, provider: provider) ? preset.textModel : "")
    }

    private var visionProvider: Binding<VoiceProvider> {
        Binding(get: { preset.visionModel?.provider ?? .openAI },
                set: { provider in
                    guard provider != preset.visionModel?.provider else { return }
                    preset.visionModel = VisionModel(provider: provider, model: "")
                    refreshKeys()
                })
    }

    private var visionModelName: Binding<String> {
        Binding(get: { preset.visionModel?.model ?? "" },
                set: { preset.visionModel = VisionModel(provider: preset.visionModel?.provider ?? .openAI, model: $0) })
    }

    /// The text model reads the window the user dictates into, so it spells names and terms as they appear there.
    @ViewBuilder private var screenContext: some View {
        Picker("Screen context", selection: $preset.screenContext) {
            ForEach(ScreenContext.allCases) { Text(Self.screenContextName($0)).tag($0) }
        }
        .pickerStyle(.segmented).frame(width: 380, alignment: .leading)
        .disabled(preset.textProvider == nil)
        if preset.textProvider == nil {
            caption("Screen context is read by the text model: choose a text cleanup provider above to use it.")
        } else {
            switch preset.screenContext {
            case .off:
                caption("When on, the text model sees the words in the window you dictate into, such as names and the message you reply to, and spells and phrases the cleanup to fit.")
            case .text:
                caption("When you start, the window you dictate into is captured and its text is recognized on this Mac. The screenshot is kept in memory only and never saved.")
            case .textAndImage:
                caption("The window's text is recognized on this Mac, and an image model describes the screenshot while you speak. If it takes longer than 8 seconds, only the text is used. The screenshot is never saved.")
                visionChoice
            }
            if preset.screenContext != .off && !screenAllowed { screenPermissionHint }
        }
    }

    @ViewBuilder private var visionChoice: some View {
        let provider = visionProvider.wrappedValue
        Picker("Image provider", selection: visionProvider) {
            ForEach(VoiceProvider.allCases.filter(\.supportsImages)) { Text(Self.providerName($0)).tag($0) }
        }.frame(width: 260, alignment: .leading)
        if provider != preset.speechProvider, provider != preset.textProvider { keyRow(provider) }
        if savedKeys.contains(provider.rawValue) {
            VoiceModelPicker(model: model, provider: provider, purpose: .vision, baseURL: "", keyVersion: keyVersion, selection: visionModelName)
            caption("Only models that read images are listed. It can be a different model from the cleanup model.")
        }
    }

    private var screenPermissionHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Molanzi needs Screen Recording permission to read the window. Until it has it, dictation works without screen context.")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Open Screen Recording Settings") { ScreenPermission.openSettings() }
                caption("macOS may ask you to quit and reopen Molanzi after you allow it.")
            }
        }
    }

    /// The text model translates while it cleans up, in the same request.
    @ViewBuilder private var translation: some View {
        Picker("Translate to", selection: $preset.translateTo) {
            Text("Don't translate").tag(String?.none)
            Divider()
            ForEach(SpokenLanguageSettings.addable([]), id: \.self) { Text(SpokenLanguages.name($0)).tag(String?.some($0)) }
        }
        .frame(width: 260, alignment: .leading)
        .disabled(preset.textProvider == nil)
        if preset.textProvider == nil {
            caption("Translation is done by the text model: choose one above to translate what you say.")
        } else if let target = preset.translateTo {
            caption("The text model cleans up what you say and writes it in " + SpokenLanguages.name(target)
                + ", in the same request. Text already in " + SpokenLanguages.name(target) + " stays as it is.")
        }
    }

    @ViewBuilder private func cleanupDetails(_ provider: VoiceProvider) -> some View {
        if provider == .custom {
            TextField("Server address", text: $preset.baseURL).textFieldStyle(MolanziTextFieldStyle())
        }
        if provider == .local { LocalModelList(store: model.localModels, kind: .text, selection: $preset.textModel) }
        if provider != preset.speechProvider, provider.usesKey { keyRow(provider) }
        // A custom server may work without a key, so its address is enough.
        if savedKeys.contains(provider.rawValue) || (provider == .custom && !preset.baseURL.isEmpty) {
            VoiceModelPicker(model: model, provider: provider, purpose: .text,
                             baseURL: preset.baseURL, keyVersion: keyVersion, selection: $preset.textModel)
            Picker("Effort", selection: $preset.effort) {
                Text("Model default").tag(DictationPreset.Effort?.none)
                ForEach(DictationPreset.Effort.allCases) { Text(Self.effortName($0)).tag(DictationPreset.Effort?.some($0)) }
            }.frame(width: 260, alignment: .leading)
            caption("Higher effort is slower. A model that does not support the level reports it in the test below.")
        }
        if VoiceModelCatalog.isLive(preset.speechModel) {
            Toggle("Correct while I speak", isOn: $preset.correctsEarly).toggleStyle(.checkbox)
            caption("Faster, but sends the words so far several times, so it uses more tokens.")
        }
        HStack {
            Text("Cleanup instructions").font(.callout)
            Spacer()
            caption("\(preset.instructions.count) of \(DictationPreset.maximumInstructions) characters")
        }
        editor($preset.instructions, height: 110, label: "Cleanup instructions")
        caption("Leave empty to fix only punctuation, casing, and obvious recognition errors.")
    }

    static func effortName(_ effort: DictationPreset.Effort) -> String {
        switch effort {
        case .none: return "None"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra high"
        case .max: return "Maximum"
        }
    }

    private func editor(_ text: Binding<String>, height: CGFloat, label: String) -> some View {
        TextEditor(text: text).font(.system(size: 13))
            .accessibilityLabel(label)
            .padding(8).frame(height: height)
            .scrollContentBackground(.hidden)
            .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Output

    private var output: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Result").font(.subheadline.bold())
            HStack(spacing: 20) {
                Toggle("Paste into the current field", isOn: $preset.pastes)
                Toggle("Copy to clipboard", isOn: $preset.copies)
            }.toggleStyle(.checkbox)
            if preset.pastes && !preset.copies {
                caption("Your previous clipboard is restored after pasting. If another app came to the front, the text stays in the clipboard instead.")
            }
        }
    }

    // MARK: Test

    private var test: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Test").font(.subheadline.bold())
                testButton
                testStatus
            }
            switch tester.phase {
            case .finished(let result): testResult(result)
            case .failed(let reason):
                Text(model.displayError(reason)).font(.callout).foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            case .recording, .processing:
                if let progress = tester.progress { DictationProgressView(progress: progress, lines: 8) }
            case .idle:
                caption("Records with the settings above, before saving. Nothing is pasted, copied, or added to History.")
            }
        }
    }

    @ViewBuilder private var testButton: some View {
        switch tester.phase {
        case .recording:
            Button { tester.stop() } label: { Label("Stop", systemImage: "stop.fill") }
        case .processing:
            Button("Cancel") { tester.cancel() }
        case .idle, .finished, .failed:
            Button { tester.start(model.fixes.apply(preset), services: model.voice) } label: { Label("Record", systemImage: "mic.fill") }
                .disabled(!preset.problems.isEmpty || !missingKeys.isEmpty || missingModel != nil)
        }
    }

    @ViewBuilder private var testStatus: some View {
        switch tester.phase {
        case .recording(let start):
            TimelineView(.periodic(from: start, by: 1)) { context in
                Text("Recording… \(Int(max(0, context.date.timeIntervalSince(start)))) s").foregroundStyle(Palette.accent)
            }
        case .processing:
            ProgressView().controlSize(.small)
            Text("Processing…").foregroundStyle(.secondary)
        case .idle, .finished, .failed:
            if let missingModel { caption("Download " + missingModel + " first.") }
            else if !missingKeys.isEmpty {
                caption("Save an API key for " + missingKeys.map { Self.providerName($0) }.joined(separator: " and ") + " first.")
            } else if !preset.problems.isEmpty { caption("Fix the problems listed below first.") }
        }
    }

    private func testResult(_ result: DictationResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let warning = result.warning {
                Text(model.displayError(warning)).font(.callout).foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            transcript("Transcript", result.raw, seconds: result.speechSeconds)
            if let seconds = result.cleanupSeconds { transcript("After cleanup", result.text, seconds: seconds) }
            DisclosureGroup("All stages and delays") { DictationStages(steps: result.steps).padding(.top, 8) }
        }
    }

    private func transcript(_ title: String, _ text: String, seconds: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            caption(title + String(format: " · %.1f s", seconds))
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: Keys

    private var missingModel: String? {
        var needed: [String] = []
        if preset.speechProvider == .local { needed.append(preset.speechModel) }
        if preset.textProvider == .local { needed.append(preset.textModel) }
        return needed.compactMap(LocalModels.find).first { model.localModels.state($0.id) != .ready }?.name
    }

    private var missingKeys: [VoiceProvider] {
        var needed = [preset.speechProvider]
        if let text = preset.textProvider, text != .custom, text != preset.speechProvider { needed.append(text) }
        if preset.describesScreen, let vision = preset.visionModel?.provider, !needed.contains(vision) { needed.append(vision) }
        return needed.filter { $0.usesKey && !savedKeys.contains($0.rawValue) }
    }

    private func keyRow(_ provider: VoiceProvider) -> some View {
        let id = provider.rawValue
        let saved = savedKeys.contains(id)
        let typed = keyText[id]
        let text = Binding(get: { keyText[id] ?? (saved ? KeyMask.text : "") },
                           set: { value in
                               // The field reports its own dots when it gains focus.
                               guard value != KeyMask.text else { return }
                               keyText[id] = KeyMask.typed(value)
                           })
        return HStack {
            SecureField("API key", text: text)
                .textFieldStyle(MolanziTextFieldStyle())
                .focused($focusedKey, equals: id)
                .onSubmit { if let typed, !typed.isEmpty { storeKey(typed, provider) } }
                .accessibilityLabel(Self.providerName(provider) + " API key")
                .accessibilityValue(saved && typed == nil ? "Saved" : "")
            Button(saved ? "Replace key" : "Save key") { storeKey(typed ?? "", provider) }.disabled((typed ?? "").isEmpty)
            if saved { Button("Delete key") { storeKey("", provider) } }
        }
    }

    private func storeKey(_ value: String, _ provider: VoiceProvider) {
        keyError = model.voice.saveKey(value, provider, preset.baseURL) ? nil : "The Keychain could not be opened, so the key was not changed."
        keyText[provider.rawValue] = nil
        focusedKey = nil
        keyVersion += 1
        refreshKeys()
    }

    private func refreshKeys() {
        savedKeys = Set(VoiceProvider.allCases.filter { $0.usesKey && model.voice.hasKey($0, preset.baseURL) }.map(\.rawValue))
    }
}

/// The models a provider returned; any other model can be typed in.
private struct VoiceModelPicker: View {
    @ObservedObject var model: AppModel
    let provider: VoiceProvider
    let purpose: VoiceModelCatalog.Purpose
    let baseURL: String
    let keyVersion: Int
    @Binding var selection: String
    @State private var models: [String] = []
    @State private var loading = false
    @State private var error: String?
    @State private var manual = false
    @State private var reload = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Model")
                if loading {
                    ProgressView().controlSize(.small)
                    Text("Loading models…").foregroundStyle(.secondary)
                } else if manual {
                    TextField("Model", text: $selection).textFieldStyle(MolanziTextFieldStyle())
                    if !models.isEmpty {
                        Button { manual = false } label: { Image(systemName: "list.bullet") }
                            .help("Choose from list").accessibilityLabel("Choose from list")
                    }
                } else if !models.isEmpty {
                    menu
                } else {
                    Button("Retry") { reload += 1 }
                    Button("Enter manually…") { manual = true }
                }
            }
            if let error, !loading {
                Text(model.displayError(error)).font(.callout).foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: loadID) { await load() }
    }

    private var loadID: String { [provider.rawValue, baseURL, String(keyVersion), String(reload)].joined(separator: "|") }
    private var title: String { selection.isEmpty ? "Choose a model" : selection }
    private var grouped: Bool { models.count > 60 && models.contains { $0.contains("/") } }
    private var groups: [(String, [String])] {
        var result: [String: [String]] = [:]
        for id in models { result[String(id.prefix { $0 != "/" }), default: []].append(id) }
        return result.keys.sorted().map { ($0, result[$0] ?? []) }
    }

    private var menu: some View {
        Menu {
            // Long lists are grouped by vendor.
            if grouped {
                ForEach(groups, id: \.0) { group in
                    Menu(group.0) { ForEach(group.1, id: \.self) { choice($0) } }
                }
            } else if purpose == .speech && models.contains(where: VoiceModelCatalog.isLive) {
                Section("After you finish speaking") { choices { !VoiceModelCatalog.isLive($0) && (provider != .google || VoiceModelCatalog.isDedicated($0)) } }
                Section("Live, while you speak") { choices(VoiceModelCatalog.isLive) }
                if provider == .google { Section("General Gemini models") { choices { !VoiceModelCatalog.isDedicated($0) } } }
            } else {
                ForEach(models, id: \.self) { choice($0) }
            }
            Divider()
            Button("Enter manually…") { manual = true }
        } label: {
            Label { Text(title).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "chevron.down") }
                .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("Model").accessibilityValue(selection)
    }

    private func choices(_ included: (String) -> Bool) -> some View {
        ForEach(models.filter(included), id: \.self) { choice($0) }
    }

    private func choice(_ id: String) -> some View {
        Button { selection = id } label: {
            if id == selection { Label(id, systemImage: "checkmark") } else { Text(id) }
        }
    }

    private func load() async {
        models = []
        error = nil
        loading = true
        // Wait for a pause while the address is typed; a cancelled load changes nothing.
        if provider == .custom { try? await Task.sleep(nanoseconds: 500_000_000) }
        guard !Task.isCancelled else { return }
        do {
            let result = try await model.voice.models(provider, purpose, baseURL)
            guard !Task.isCancelled else { return }
            models = result
            if result.isEmpty { error = "The provider returned no usable models." }
            // Replace a suggested speech model that this account does not have.
            else if purpose == .speech, !manual, selection.isEmpty || selection == VoiceModelCatalog.suggestedSpeechModel(provider),
                    !result.contains(selection) { selection = result[0] }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

/// The connected audio inputs, kept current while devices are added or removed.
@MainActor final class MicrophoneList: ObservableObject {
    @Published private(set) var devices: [AudioInputDevice] = []
    private var observation: AnyObject?

    func start() {
        refresh()
        guard observation == nil else { return }
        observation = AudioInputDevices.observe { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() { devices = AudioInputDevices.current() }
}
