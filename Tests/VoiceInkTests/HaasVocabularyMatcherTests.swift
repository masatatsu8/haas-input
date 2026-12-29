import XCTest
@testable import VoiceInk

final class HaasVocabularyMatcherTests: XCTestCase {
    private func entry(_ name: String, _ readings: [String], _ category: HaasVocabularyCategory = .other) -> HaasVocabularyEntry {
        HaasVocabularyEntry(id: UUID(), writtenForm: name, readings: readings, category: category)
    }

    func testReplacesMisrecognizedSpansWhoseReadingMatchesAnEntry() {
        let matcher = HaasVocabularyMatcher(entries: [
            entry("斎藤", ["さいとう"], .person), entry("JiHAN Prime", ["ジハンプライム"], .product),
            entry("Haas", ["ハース"], .product),
        ])
        XCTAssertEqual(matcher.apply(to: "齋藤さんに次半プライムの改正内容を確認します。"),
                       "斎藤さんにJiHAN Primeの改正内容を確認します。")
        XCTAssertEqual(matcher.apply(to: "明日の会議でハースの精度を報告します。"), "明日の会議でHaasの精度を報告します。")
    }

    func testKeepsTextThatAlreadyUsesTheWrittenForm() {
        let matcher = HaasVocabularyMatcher(entries: [entry("JiHAN Prime", ["ジハンプライム"]), entry("斎藤", ["さいとう"])])
        XCTAssertEqual(matcher.apply(to: "JiHAN Primeの件で斎藤さんに連絡します。"), "JiHAN Primeの件で斎藤さんに連絡します。")
    }

    func testRecognitionHintMustKeepTheSurroundingWordsAndCannotOverrideOtherEntries() {
        let matcher = HaasVocabularyMatcher(entries: [
            entry("Haas", ["ハース"]), entry("JiHAN", ["じはん"]), entry("バース", []),
        ])
        for (original, hint) in [
            ("マースの担当者です", "Haasです"),
            ("マースで再開する", "Haasで開始する"),
            ("マウスをクリック", "Haasをクリック"),
            ("バースを選択", "Haasを選択"),
            ("自販機を使う", "JiHAN機を使う"),
            ("番号は1234", ""),
        ] {
            let result = matcher.verifiedText(
                plain: original, suggested: hint, afterReplacements: original, protecting: [])
            XCTAssertEqual(result, original)
        }
        let competing = [entry("Haas", ["ハース"]), entry("Base", ["バース"])]
        for entries in [competing, competing + [entry("Birth", ["バース"])]] {
            let ambiguous = HaasVocabularyMatcher(entries: entries)
            let result = ambiguous.verifiedText(
                plain: "マース", suggested: "Haas", afterReplacements: "マース", protecting: [])
            XCTAssertEqual(result, "マース")
        }
    }

    func testSpokenEnglishAliasOnlyReplacesItsOwnSpan() {
        let matcher = HaasVocabularyMatcher(entries: [entry("NOVA", ["Nova Works"])])
        for (original, expected) in [("Nova Worksの件", "NOVAの件"), ("Nova Worksの担当の件", "Nova Worksの担当の件")] {
            let result = matcher.verifiedText(
                plain: original, suggested: "NOVAの件", afterReplacements: original, protecting: [])
            XCTAssertEqual(result, expected)
        }
    }

    func testIgnoresShortReadingsAmbiguousKeysAndNonJapaneseTokens() {
        let matcher = HaasVocabularyMatcher(entries: [
            entry("可", ["か"]), entry("SEI", ["せい"]),
            entry("西藤", ["さいとう"]), entry("齊藤", ["サイトウ"]),
            entry("ジハン", ["じはん"]),
        ])
        XCTAssertEqual(matcher.apply(to: "せいかの確認"), "せいかの確認")
        XCTAssertEqual(matcher.apply(to: "齋藤さん"), "齋藤さん")
        XCTAssertEqual(matcher.apply(to: "JiHAN の件"), "JiHAN の件")
    }

    func testUsesKanaOnlyWrittenFormAsItsOwnReadingAcrossMiddleDots() {
        let matcher = HaasVocabularyMatcher(entries: [entry("サードインテリジェンス", [])])
        XCTAssertEqual(matcher.apply(to: "サード・インテリジェンスの資料"), "サードインテリジェンスの資料")
    }

    func testDoesNotRewriteProtectedTexts() {
        let matcher = HaasVocabularyMatcher(entries: [entry("JiHAN", ["じはん"])])
        XCTAssertEqual(matcher.apply(to: "自販の件"), "JiHANの件")
        XCTAssertEqual(matcher.apply(to: "自販の件", protecting: ["自販"]), "自販の件")
        XCTAssertEqual(matcher.apply(to: "自販機の件"), "自販機の件")
        XCTAssertEqual(matcher.apply(to: "次半の件"), "JiHANの件")
    }

    func testKanjiAliasReadingsAreConvertedToKana() {
        let matcher = HaasVocabularyMatcher(entries: [entry("JiHAN Prime", ["自販プライム"])])
        XCTAssertEqual(matcher.apply(to: "次半プライムの件"), "JiHAN Primeの件")
    }

    func testDoesNotRewriteOtherEntriesWrittenForms() {
        let matcher = HaasVocabularyMatcher(entries: [entry("次半", []), entry("JiHAN", ["じはん"])])
        XCTAssertEqual(matcher.apply(to: "次半"), "次半")
        XCTAssertEqual(matcher.apply(to: "自販"), "JiHAN")
    }

    func testLongerEntryContainingAnotherWrittenFormStillMatches() {
        // 認識が登録済みの「斎藤」を書いても、それを丸ごと含み、正式表記にも「斎藤」を残す長い語には置き換える
        let matcher = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"]), entry("斎藤博", ["さいとうひろし"])])
        XCTAssertEqual(matcher.apply(to: "私の名前は斎藤浩です。"), "私の名前は斎藤博です。")
        XCTAssertEqual(matcher.apply(to: "私の名前は斉藤浩です。"), "私の名前は斎藤博です。")
        XCTAssertEqual(matcher.apply(to: "私の名前は斎藤博です。"), "私の名前は斎藤博です。")
        // 正式表記に「斎藤」を残さない語には置き換えない
        let other = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"]), entry("西藤博", ["さいとうひろし"])])
        XCTAssertEqual(other.apply(to: "斎藤浩さん"), "斎藤浩さん")
        // 登録済みの語が範囲からはみ出す (一部だけ重なる) 場合も置き換えない
        let partial = HaasVocabularyMatcher(entries: [entry("浩さん", []), entry("斎藤博", ["さいとうひろし"])])
        XCTAssertEqual(partial.apply(to: "斎藤浩さん"), "斎藤浩さん")
        // 登録語そのものの範囲は、それを含む別の語にしない
        let same = HaasVocabularyMatcher(entries: [entry("次半", []), entry("次半Prime", ["じはん"])])
        XCTAssertEqual(same.apply(to: "次半の件"), "次半の件")
        // 範囲の中の登録語を、置き換えで減らさない
        let twice = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"]), entry("斎藤斉藤", ["さいとうさいとう"])])
        XCTAssertEqual(twice.apply(to: "斎藤斎藤"), "斎藤斎藤")
        // 保護語に重なる範囲は今までどおり置き換えない
        let protected = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"]), entry("斎藤博", ["さいとうひろし"])])
        XCTAssertEqual(protected.apply(to: "斎藤浩です", protecting: ["斎藤浩"]), "斎藤浩です")
    }

    func testGapRuleJoinsOnSpaceAndMiddleDotButBreaksOnPunctuation() {
        let matcher = HaasVocabularyMatcher(entries: [entry("X", ["じはんぷらいむ"])])
        XCTAssertEqual(matcher.apply(to: "次半プライム"), "X")
        XCTAssertEqual(matcher.apply(to: "次半・プライム"), "X")
        XCTAssertEqual(matcher.apply(to: "次半 プライム"), "X")
        XCTAssertEqual(matcher.apply(to: "次半、プライム"), "次半、プライム")
    }

    func testLongestMatchBeatsShorterMatch() {
        let matcher = HaasVocabularyMatcher(entries: [entry("A", ["じはん"]), entry("B", ["じはんぷらいむ"])])
        XCTAssertEqual(matcher.apply(to: "次半プライムの件"), "Bの件")
        XCTAssertEqual(matcher.apply(to: "次半の件"), "Aの件")
    }

    func testSpanIsCappedAtEightTokens() {
        let eight = HaasVocabularyMatcher(entries: [entry("X", ["カキクケコサシス"])])
        XCTAssertEqual(eight.apply(to: "カ・キ・ク・ケ・コ・サ・シ・ス"), "X")
        let nine = HaasVocabularyMatcher(entries: [entry("X", ["カキクケコサシスセ"])])
        XCTAssertEqual(nine.apply(to: "カ・キ・ク・ケ・コ・サ・シ・ス・セ"), "カ・キ・ク・ケ・コ・サ・シ・ス・セ")
    }

    func testKeyLengthBoundaryAcceptsThreeAndRejectsTwo() {
        XCTAssertEqual(HaasVocabularyMatcher(entries: [entry("X", ["じはん"])]).apply(to: "次半"), "X")
        XCTAssertEqual(HaasVocabularyMatcher(entries: [entry("X", ["じは"])]).apply(to: "字は"), "字は")
    }

    func testSurroundingSpacesAndPunctuationArePreserved() {
        let matcher = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"])])
        XCTAssertEqual(matcher.apply(to: " 「齋藤さん」 、 確認 "), " 「斎藤さん」 、 確認 ")
    }

    func testWrittenFormsAreTrimmedAndDeduplicated() {
        let matcher = HaasVocabularyMatcher(entries: [entry(" Haas ", []), entry("Haas", []), entry("  ", []), entry("斎藤", [])])
        XCTAssertEqual(matcher.writtenForms, ["Haas", "斎藤"])
    }

    func testEmptyMatcherReturnsInputUnchanged() {
        XCTAssertEqual(HaasVocabularyMatcher.empty.apply(to: "齋藤さん"), "齋藤さん")
    }

    func testOrdinaryJapaneseStaysUnchanged() {
        let matcher = HaasVocabularyMatcher(entries: [
            entry("Haas", ["ハース"], .product), entry("斎藤", ["さいとう"], .person),
            entry("JiHAN Prime", ["ジハンプライム"], .product), entry("JiHAN", ["じはん"]),
        ])
        for sentence in ["会議は明日です", "私は明日休みます", "今日は明日の準備をします",
                         "3時半に集合", "何時半ですか", "自販機の前"] {
            XCTAssertEqual(matcher.apply(to: sentence), sentence, sentence)
        }
    }

    func testKanjiNameInsideLongerCompoundIsLeftAlone() {
        // 受け入れる代償: 漢字に挟まれた範囲は、正しい誤認識でも置換しない。
        let matcher = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"], .person)])
        XCTAssertEqual(matcher.apply(to: "齋藤部長に連絡"), "齋藤部長に連絡")
    }

    func testKanjiWithoutReadingNeverJoinsASpan() {
        let matcher = HaasVocabularyMatcher(entries: [entry("Haas", ["ハース"], .product)])
        XCTAssertEqual(matcher.apply(to: "髙 ハース"), "髙 Haas")
        XCTAssertEqual(matcher.apply(to: "ハース 髙"), "Haas 髙")
    }

    func testRejectsOnlyParticleEdgedSpans() {
        let matcher = HaasVocabularyMatcher(entries: [entry("新宿", ["しんじゅく"])])
        XCTAssertEqual(matcher.apply(to: "しんじゅくのオフィス"), "新宿のオフィス")
    }

    func testFallsBackToShorterCandidateWhenLongestIsRejected() {
        let matcher = HaasVocabularyMatcher(entries: [entry("斎藤", ["さいとう"], .person), entry("Saitoto", ["さいとうと"])])
        XCTAssertEqual(matcher.apply(to: "齋藤と話す"), "斎藤と話す")
    }
}
