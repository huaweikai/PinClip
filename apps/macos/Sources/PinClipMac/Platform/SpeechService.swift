import AVFoundation
import Foundation

/// Zero-dependency native macOS TTS service backed by `AVSpeechSynthesizer`.
final class SpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    enum Target: Equatable {
        case source
        case result
    }

    @Published private(set) var activeTarget: Target?

    private let synthesizer = AVSpeechSynthesizer()
    private var currentUtterance: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    deinit {
        synthesizer.delegate = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    func toggleSpeak(_ text: String, languageCode: String?, target: Target) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if activeTarget == target && synthesizer.isSpeaking {
            stop()
            return
        }

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        let bcp47 = Self.resolveVoiceIdentifier(languageCode: languageCode, sampleText: trimmed)
        if let voice = AVSpeechSynthesisVoice(language: bcp47) {
            utterance.voice = voice
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        currentUtterance = utterance
        activeTarget = target
        synthesizer.speak(utterance)
    }

    func stop() {
        currentUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if activeTarget != nil {
            activeTarget = nil
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentUtterance === utterance else { return }
            self.currentUtterance = nil
            self.activeTarget = nil
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentUtterance === utterance else { return }
            self.currentUtterance = nil
            self.activeTarget = nil
        }
    }

    private static func resolveVoiceIdentifier(languageCode: String?, sampleText: String) -> String {
        let raw = (languageCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "zh", "zh-cn", "zh-hans": return "zh-CN"
        case "zh-tw", "zh-hk", "zh-hant": return "zh-TW"
        case "en", "en-us": return "en-US"
        case "en-gb": return "en-GB"
        case "ja", "jp": return "ja-JP"
        case "ko", "kr": return "ko-KR"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "es": return "es-ES"
        case "ru": return "ru-RU"
        default:
            if !raw.isEmpty && raw != "auto" {
                return raw
            }
            return guessLanguageFromScript(sampleText)
        }
    }

    private static func guessLanguageFromScript(_ text: String) -> String {
        var han = 0
        var kana = 0
        var hangul = 0
        var cyrillic = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) {
                kana += 1
            } else if (0xAC00...0xD7AF).contains(v) {
                hangul += 1
            } else if (0x4E00...0x9FFF).contains(v) {
                han += 1
            } else if (0x0400...0x04FF).contains(v) {
                cyrillic += 1
            }
        }
        if kana > 0 { return "ja-JP" }
        if hangul > 0 { return "ko-KR" }
        if cyrillic > 2 { return "ru-RU" }
        if han > 0 { return "zh-CN" }
        return "en-US"
    }
}
