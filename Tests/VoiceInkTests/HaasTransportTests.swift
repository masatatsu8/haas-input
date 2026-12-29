import Foundation
import XCTest
@testable import VoiceInk

final class HaasTransportTests: XCTestCase {
    func testRealtimeDictionarySendsOneKeywordPerEntryAndKeepsReadingsTogether() throws {
        let settings = HaasRealtimeClient.transcriptionSettings(
            vocabulary: "Haas=ハース,はーす\nJiHAN Prime=ジハンプライム,自販プライム\nFoo, Inc.")
        let data = try JSONSerialization.data(withJSONObject: settings)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(request["model"] as? String, "Haas-ja-v1.5")
        XCTAssertEqual(request["keywords"] as? [String], [
            "Haas=ハース,はーす", "JiHAN Prime=ジハンプライム,自販プライム", "Foo, Inc.",
        ])
        XCTAssertEqual(request["keywords_guard"] as? Bool, true)
        XCTAssertNil(request["keywords_alpha"])
        XCTAssertNil(request["words"])
        XCTAssertNil(request["words_alpha"])
        XCTAssertNil(request["words_guard"])
    }

    func testLegacyFullWidthSeparatorsCannotCreateUnintendedKeywords() {
        let settings = HaasRealtimeClient.transcriptionSettings(
            vocabulary: "A＝B=エーイコールビー\n製品=サンプル、試作,サンプル，試作,サンプル\n開発、運用")
        XCTAssertEqual(settings["keywords"] as? [String], ["製品=サンプル", "開発、運用"])
    }

    func testRealtimeOmitsKeywordOptionsWithoutADictionary() {
        let settings = HaasRealtimeClient.transcriptionSettings(vocabulary: "")
        XCTAssertEqual(settings as? [String: String], ["model": "Haas-ja-v1.5", "language": "ja"])
    }

    func testDictionaryCannotSwallowANameBetweenACompanyAndTheEndOfASentence() throws {
        let matcher = HaasVocabularyMatcher(entries: [
            HaasVocabularyEntry(id: UUID(), writtenForm: "株式会社NOVA", readings: ["かぶしきかいしゃのば"], category: .company),
        ])
        var delivery = HaasSessionTranscript(replacements: try WordReplacementPlan(records: []), vocabulary: matcher)
        var comparison = HaasDictionaryComparison()
        try markSpeech("plain", start: 500, end: 4200, dictionary: false, in: &comparison)
        try markSpeech("hint", start: 500, end: 4200, dictionary: true, in: &comparison)
        let plain = try completion("plain", "株式会社ノバの佐藤太郎です。")
        XCTAssertNil(comparison.receive(plain, fromDictionary: false))
        XCTAssertTrue(comparison.waitingForDictionary)
        let result = try XCTUnwrap(comparison.receive(completion("hint", "株式会社NOVAです。"), fromDictionary: true))
        XCTAssertFalse(comparison.waitingForDictionary)
        XCTAssertEqual(result.itemID, "plain")
        let text = try XCTUnwrap(result.transcript)
        XCTAssertEqual(delivery.commit(id: "plain", rawText: text, suggestion: result.dictionarySuggestion), "株式会社NOVAの佐藤太郎です。")
    }

    func testPairedSuggestionsRespectExplicitReplacementsAndTheirOutput() throws {
        let matcher = HaasVocabularyMatcher(entries: [
            HaasVocabularyEntry(id: UUID(), writtenForm: "Haas", readings: ["ハース"], category: .product),
            HaasVocabularyEntry(id: UUID(), writtenForm: "NOVA", readings: ["Nova Works"], category: .product),
        ])
        for (source, target, plain, hint, expected) in [
            ("マース", "火星", "マースの件", "Haasの件", "火星の件"),
            ("マース", "火星", "マースとマース", "Haasとマース", "火星と火星"),
            ("惑星", "マース", "マースの件", "Haasの件", "マースの件"),
            ("マースの件", "火星の話", "マースの件", "Haasの件", "火星の話"),
            ("nova works", "新星", "Nova Worksの件", "NOVAの件", "新星の件"),
            ("Work", "作業", "Nova Worksの件", "NOVAの件", "NOVAの件"),
            ("テスト", "テスト済み", "テストとマース", "テストとHaas", "テスト済みとHaas"),
            ("予定事項", "新", "予定事項マースの件", "予定事項Haasの件", "火星ースの件"),
        ] {
            let plan = try WordReplacementPlan(records: [
                .init(id: UUID(), originalText: source, replacementText: target, dateAdded: Date()),
                .init(id: UUID(), originalText: "新マ", replacementText: "火星", dateAdded: Date()),
            ])
            var transcript = HaasSessionTranscript(replacements: plan, vocabulary: matcher)
            var comparison = HaasDictionaryComparison()
            try markSpeech("a", start: 0, end: 950, dictionary: false, in: &comparison)
            try markSpeech("x", start: 0, end: 950, dictionary: true, in: &comparison)
            XCTAssertNil(comparison.receive(try completion("x", hint), fromDictionary: true))
            let result = try XCTUnwrap(comparison.receive(completion("a", plain), fromDictionary: false))
            var transport = HaasRealtimeTranscript()
            _ = try transport.receive(event("input_audio_buffer.committed", id: "a"))
            let events = try transport.receive(result)
            guard case .committed(let id, let raw, let suggestion) = events.first else {
                return XCTFail("No committed segment")
            }
            XCTAssertEqual(raw, plain)
            XCTAssertEqual(suggestion, hint)
            XCTAssertEqual(transcript.commit(id: id, rawText: raw, suggestion: suggestion), expected, source)
            XCTAssertEqual(transcript.preview(rawText: transport.preview + "です"), expected + "です", source)
        }
    }

    func testPairingUsesBothBoundariesAndNeverMixesNeighboringSpeech() throws {
        var comparison = HaasDictionaryComparison()
        try markSpeech("a", start: 100, end: 950, dictionary: false, in: &comparison)
        try markSpeech("b", start: 1200, end: 2050, dictionary: false, in: &comparison)
        try markSpeech("x", start: 1200, end: 2050, dictionary: true, in: &comparison)
        try markSpeech("y", start: 100, end: 900, dictionary: true, in: &comparison)
        for id in ["x", "y"] {
            XCTAssertNil(comparison.receive(try completion(id, "Haasです。"), fromDictionary: true))
        }
        XCTAssertNil(comparison.receive(try completion("a", "マースです。"), fromDictionary: false))
        let result = comparison.receive(try completion("b", "マースです。"), fromDictionary: false)
        XCTAssertEqual(result?.itemID, "b")
        XCTAssertEqual(result?.transcript, "マースです。")
        XCTAssertEqual(result?.dictionarySuggestion, "Haasです。")
        XCTAssertEqual(comparison.unverified.map(\.itemID), ["a"])
        XCTAssertEqual(comparison.unverified.map(\.transcript), ["マースです。"])
    }

    private func markSpeech(
        _ id: String, start: Int, end: Int, dictionary: Bool, in comparison: inout HaasDictionaryComparison
    ) throws {
        for (kind, field, value) in [("started", "audio_start_ms", start), ("stopped", "audio_end_ms", end)] {
            let payload: [String: Any] = ["type": "input_audio_buffer.speech_\(kind)", "item_id": id, field: value]
            let data = try JSONSerialization.data(withJSONObject: payload)
            _ = comparison.receive(try JSONDecoder().decode(HaasServerEvent.self, from: data), fromDictionary: dictionary)
        }
    }

    private func completion(_ id: String, _ text: String) throws -> HaasServerEvent {
        try event("conversation.item.input_audio_transcription.completed", id: id, transcript: text, stop: "complete")
    }

    func testFinalTextReplacesDeltasAndDuplicateCompletionDoesNotRedeliver() throws {
        var transcript = HaasRealtimeTranscript()
        _ = try transcript.receive(event("input_audio_buffer.speech_started", id: "a"))
        _ = try transcript.receive(event("conversation.item.input_audio_transcription.delta", id: "a", delta: "ボイスインク"))
        XCTAssertEqual(transcript.preview, "ボイスインク")
        _ = try transcript.receive(event("input_audio_buffer.committed", id: "a"))
        XCTAssertFalse(transcript.isComplete)

        let completed = try event(
            "conversation.item.input_audio_transcription.completed", id: "a", transcript: "VoiceInk", stop: "complete")
        let first = try transcript.receive(completed)
        XCTAssertEqual(commits(first).map(\.text), ["VoiceInk"])
        XCTAssertEqual(transcript.fullText, "VoiceInk")
        XCTAssertEqual(transcript.preview, "VoiceInk")
        XCTAssertTrue(transcript.isComplete)
        XCTAssertTrue(try transcript.receive(completed).isEmpty)
    }

    func testOutOfOrderResultsAreDeliveredInAudioOrderWithExactBrandSpelling() throws {
        var transcript = HaasRealtimeTranscript()
        for id in ["a", "b"] {
            _ = try transcript.receive(event("input_audio_buffer.speech_started", id: id))
            _ = try transcript.receive(event("input_audio_buffer.committed", id: id))
        }
        let later = try transcript.receive(event(
            "conversation.item.input_audio_transcription.completed", id: "b", transcript: "Amazon S3。", stop: "complete"))
        XCTAssertTrue(commits(later).isEmpty)
        let ordered = try transcript.receive(event(
            "conversation.item.input_audio_transcription.completed", id: "a", transcript: "JiHAN Prime は", stop: "complete"))
        XCTAssertEqual(commits(ordered).map(\.id), ["a", "b"])
        XCTAssertEqual(transcript.fullText, "JiHAN Prime はAmazon S3。")
    }

    func testTruncatedAndFailedResultsCannotBecomeCommittedText() throws {
        for json in [
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"途中","stop":"model_limit"}"#,
            #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"a","error":{"code":"out_of_memory","message":"failed"}}"#,
        ] {
            var transcript = HaasRealtimeTranscript()
            _ = try transcript.receive(event("input_audio_buffer.committed", id: "a"))
            XCTAssertThrowsError(try transcript.receive(JSONDecoder().decode(HaasServerEvent.self, from: Data(json.utf8))))
            XCTAssertEqual(transcript.fullText, "")
            XCTAssertFalse(transcript.isComplete)
        }
    }

    func testResamplesStereo48kHzToMono24kHzAcrossUnevenChunks() throws {
        let rate = 48_000.0
        let mono = sine(frequency: 1_000, amplitude: 0.5, sampleRate: rate, frames: 48_000)
        let stereo = mono.flatMap { [$0, $0] }
        let converted = try resample(stereo, sampleRate: rate, channelCount: 2)
        XCTAssertEqual(converted.count, 24_000)
        let crossings = (2_401..<21_600).filter { converted[$0 - 1] <= 0 && converted[$0] > 0 }.count
        XCTAssertEqual(Double(crossings), 800, accuracy: 2)
        XCTAssertEqual(rms(converted[2_400..<21_600]), 0.5 / 2.squareRoot() * 32_767, accuracy: 300)
    }

    func testResamples44_1kHzWithoutDroppingFramesAtBufferBoundaries() throws {
        let rate = 44_100.0
        let input = sine(frequency: 1_000, amplitude: 0.5, sampleRate: rate, frames: 44_100)
        let converted = try resample(input, sampleRate: rate, channelCount: 1)
        XCTAssertEqual(converted.count, 24_000)
        let crossings = (2_401..<21_600).filter { converted[$0 - 1] <= 0 && converted[$0] > 0 }.count
        XCTAssertEqual(Double(crossings), 800, accuracy: 2)
    }

    func testFiltersFrequenciesAbove12kHzBeforeDownsampling() throws {
        let rate = 48_000.0
        let input = sine(frequency: 18_000, amplitude: 0.5, sampleRate: rate, frames: 48_000)
        let converted = try resample(input, sampleRate: rate, channelCount: 1)
        // Without a low-pass filter, 18 kHz folds back to 6 kHz at nearly full level (about 11,585).
        XCTAssertLessThan(rms(converted[2_400..<21_600]), 100)
    }

    func testClipsOutOfRangeSamplesInsteadOfWrappingAround() throws {
        let converted = try resample(Array(repeating: 1.5, count: 4_800), sampleRate: 48_000, channelCount: 1)
        XCTAssertTrue(converted[600..<1_800].allSatisfy { $0 == Int16.max })
    }

    func testConverterRejectsInputAfterFinish() throws {
        let converter = try HaasPCMConverter(inputSampleRate: 48_000)
        _ = try converter.finish()
        XCTAssertTrue(try converter.finish().isEmpty)
        let samples: [Float32] = [0, 0]
        XCTAssertThrowsError(try samples.withUnsafeBufferPointer { buffer in
            try converter.convert(interleaved: buffer.baseAddress!, frameCount: 2, channelCount: 1)
        })
    }

    private func sine(frequency: Double, amplitude: Double, sampleRate: Double, frames: Int) -> [Float32] {
        (0..<frames).map { Float32(sin(2 * Double.pi * frequency * Double($0) / sampleRate) * amplitude) }
    }

    /// Feeds uneven chunks, including one larger than the converter's buffer, then flushes the tail.
    private func resample(_ samples: [Float32], sampleRate: Double, channelCount: Int) throws -> [Int16] {
        let converter = try HaasPCMConverter(inputSampleRate: sampleRate, maximumInputFrames: 4_096)
        let frameSizes = [1, 19, 997, 384, 5_000, 512, 471]
        let totalFrames = samples.count / channelCount
        var output = Data()
        var offset = 0
        var chunk = 0
        try samples.withUnsafeBufferPointer { buffer in
            while offset < totalFrames {
                let frames = min(frameSizes[chunk % frameSizes.count], totalFrames - offset)
                output.append(try converter.convert(
                    interleaved: buffer.baseAddress! + offset * channelCount,
                    frameCount: frames, channelCount: channelCount))
                offset += frames
                chunk += 1
            }
        }
        output.append(try converter.finish())
        return output.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    }

    private func rms(_ samples: ArraySlice<Int16>) -> Double {
        (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
    }

    private func event(
        _ type: String, id: String, delta: String? = nil, transcript: String? = nil, stop: String? = nil
    ) throws -> HaasServerEvent {
        var payload = ["type": type, "item_id": id]
        payload["delta"] = delta
        payload["transcript"] = transcript
        payload["stop"] = stop
        return try JSONDecoder().decode(HaasServerEvent.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    private func commits(_ events: [HaasRealtimeEvent]) -> [(id: String, text: String)] {
        events.compactMap {
            if case .committed(let id, let text, _) = $0 { return (id, text) }
            return nil
        }
    }
}
