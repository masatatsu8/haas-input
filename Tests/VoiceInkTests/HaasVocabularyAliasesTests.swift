import XCTest
@testable import VoiceInk

final class HaasVocabularyAliasesTests: XCTestCase {
    private func entry(_ name: String, _ readings: [String]) -> HaasVocabularyEntry {
        HaasVocabularyEntry(id: UUID(), writtenForm: name, readings: readings, category: .company)
    }

    func testKeepsCompanyNameAndAddsKatakanaForTheLatinPartOnly() throws {
        for reading in ["かぶしきかいしゃのば", "かぶしきがいしゃのば"] {
            let saved = entry("株式会社NOVA", [reading])
            let result = try XCTUnwrap(HaasVocabularyAliases.expanded([saved]).first)
            XCTAssertEqual(result.wordsLine, "株式会社NOVA=\(reading),株式会社ノバ")
            XCTAssertEqual(result.id, saved.id)
            XCTAssertEqual(result.category, saved.category)
        }
    }

    func testPreservesJapanesePrefixAndSuffixWithoutGuessingKanji() {
        let entries = [
            entry("東京NOVA研究所", ["とうきょうのばけんきゅうしょ"]),
            entry("NOVA株式会社", ["のばかぶしきがいしゃ"]),
            entry("NovaWorks", ["のばわーくす", "ノバ工房"]),
        ]
        XCTAssertEqual(HaasVocabularyAliases.expanded(entries).map(\.readings), [
            ["とうきょうのばけんきゅうしょ", "東京ノバ研究所"],
            ["のばかぶしきがいしゃ", "ノバ株式会社"],
            ["のばわーくす", "ノバ工房", "ノバワークス"],
        ])
    }

    func testOtherWrittenFormsReadingsAndGeneratedAliasesBlockConflictsInEitherOrder() {
        let name = entry("株式会社NOVA", ["かぶしきかいしゃのば"])
        for other in [
            entry("株式会社ノバ", []),
            entry("株式会社ﾉﾊﾞ", []),
            entry("別会社", ["株式会社ノバ"]),
            entry("株式会社NOVA2", ["かぶしきがいしゃのば"]),
            entry("別法人", ["カブシキカイシャノバ"]),
        ] {
            XCTAssertEqual(HaasVocabularyAliases.expanded([name, other]), [name, other])
            XCTAssertEqual(HaasVocabularyAliases.expanded([other, name]), [other, name])
        }
    }

    func testDoesNotDuplicateManualAliasesOrTurnShortOrPunctuatedReadingsIntoNewKeywords() {
        let entries = [
            entry("株式会社NOVA", ["かぶしきかいしゃのば", "株式会社ノバ"]),
            entry("ALPHA", ["あるふぁ", "アルファ"]),
            entry("DELTA", ["でるた", "ﾃﾞﾙﾀ"]),
            entry("B", ["びー"]),
            entry("Example", ["えー、びー", "あいう＝えお", "さしす，せそ"]),
        ]
        XCTAssertEqual(HaasVocabularyAliases.expanded(entries), entries)
    }
}
