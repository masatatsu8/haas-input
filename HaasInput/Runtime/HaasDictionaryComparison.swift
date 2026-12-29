import Foundation

/// 2つのセッションで item_id は異なる。同じ PCM の開始・終了時刻が両方一致した発話だけを照合する。
struct HaasDictionaryComparison {
    private struct Interval: Hashable {
        let start: Int
        let end: Int
    }

    private struct Boundaries {
        var starts: [String: Int] = [:]
        var intervals: [String: Interval] = [:]

        mutating func record(_ event: HaasServerEvent) {
            guard let id = event.itemID else { return }
            if event.type == "input_audio_buffer.speech_started" {
                starts[id] = event.audioStartMS
            } else if event.type == "input_audio_buffer.speech_stopped",
                let start = starts.removeValue(forKey: id), let end = event.audioEndMS,
                start >= 0, end > start
            {
                intervals[id] = Interval(start: start, end: end)
            }
        }
    }

    private let matcher: HaasVocabularyMatcher
    private let replacements: WordReplacementPlan
    private var plain = Boundaries()
    private var dictionary = Boundaries()
    private var pending: [Interval: HaasServerEvent] = [:]
    private var suggestions: [Interval: String] = [:]

    init(matcher: HaasVocabularyMatcher, replacements: WordReplacementPlan) {
        self.matcher = matcher
        self.replacements = replacements
    }

    var waitingForDictionary: Bool { !pending.isEmpty }
    var unverified: [HaasServerEvent] { pending.sorted { $0.key.start < $1.key.start }.map(\.value) }

    mutating func receive(_ event: HaasServerEvent, fromDictionary: Bool) -> HaasServerEvent? {
        if fromDictionary { dictionary.record(event) } else { plain.record(event) }
        guard event.type == "conversation.item.input_audio_transcription.completed",
            let id = event.itemID, let text = event.transcript, event.stop == "complete"
        else { return fromDictionary ? nil : event }

        if fromDictionary {
            guard let interval = dictionary.intervals.removeValue(forKey: id) else { return nil }
            if let original = pending.removeValue(forKey: interval) {
                return checked(original, suggestion: text)
            }
            suggestions[interval] = text
            return nil
        }
        guard let interval = plain.intervals.removeValue(forKey: id) else { return event }
        if let suggestion = suggestions.removeValue(forKey: interval) {
            return checked(event, suggestion: suggestion)
        }
        pending[interval] = event
        return nil
    }

    private func checked(_ original: HaasServerEvent, suggestion: String) -> HaasServerEvent {
        var result = original
        if let text = original.transcript, text != suggestion,
            matcher.verifiedText(plain: text, suggested: suggestion) == suggestion,
            replacements.preservesMatches(from: text, to: suggestion)
        {
            result.transcript = suggestion
        }
        return result
    }
}
