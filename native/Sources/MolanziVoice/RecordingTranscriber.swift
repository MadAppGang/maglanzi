import Foundation
import MolanziCore

/// Transcribes one recording with exactly the code a dictation uses, outside a dictation, with keys
/// supplied by the caller instead of the Keychain. Used to measure speech models.
public enum RecordingTranscriber {
    /// `onPartial` reports the whole text so far when the model returns it piece by piece.
    public static func transcribe(_ audio: Data, preset: DictationPreset, key: @escaping @Sendable (VoiceProvider) -> String?,
                                  onPartial: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        do {
            return try await UnifiedVoiceBackend(key: { provider, _ in key(provider) }).transcribe(audio, preset: preset, onPartial: onPartial)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VoiceError {
            throw error
        } catch { throw VoiceError.provider(ProviderMessage.describe(error)) }
    }
}
