import Foundation

/// 認識時だけ読みを補う。保存・書き出しには利用者が登録した項目を使う。
enum HaasVocabularyAliases {
    static func expanded(_ entries: [HaasVocabularyEntry]) -> [HaasVocabularyEntry] {
        var affixKeys: [String: String] = ["": ""]
        var owners: [String: Set<UUID>] = [:]
        let proposals = entries.map { entry in
            let affixes = entry.readings.isEmpty ? nil : Affixes(entry.writtenForm, cache: &affixKeys)
            var seen = Set((entry.readings + [entry.writtenForm]).map {
                $0.folding(options: .widthInsensitive, locale: nil)
            })
            for spelling in seen {
                owners[HaasJapaneseReading.matchKey(spelling), default: []].insert(entry.id)
            }
            var candidates: [(reading: String, alias: String)] = []
            for reading in entry.readings {
                guard let kana = katakana(reading),
                    HaasJapaneseReading.matchKey(kana).count >= HaasVocabularyMatcher.minimumKeyLength
                else { continue }
                let alias = affixes?.spelling(for: kana) ?? kana
                guard seen.insert(alias).inserted else { continue }
                owners[HaasJapaneseReading.matchKey(alias), default: []].insert(entry.id)
                candidates.append((reading, alias))
            }
            return candidates
        }

        // ほかの項目の正式表記・読み・生成候補と競合する場合は、登録順にかかわらず追加しない。
        return zip(entries, proposals).map { entry, candidates in
            var result = entry
            for candidate in candidates {
                guard owners[HaasJapaneseReading.matchKey(candidate.reading)]?.count == 1,
                    owners[HaasJapaneseReading.matchKey(candidate.alias)]?.count == 1
                else { continue }
                result.readings.append(candidate.alias)
            }
            return result
        }
    }

    private static func katakana(_ reading: String) -> String? {
        guard let kana = reading.applyingTransform(.hiraganaToKatakana, reverse: false),
            kana.unicodeScalars.allSatisfy({
                (0x30A1...0x30FA).contains($0.value) || $0 == "ー" || $0 == "・" || CharacterSet.whitespaces.contains($0)
            })
        else { return nil }
        return kana
    }

    /// 英数字の前後にある日本語を、読みが一致するときだけ正式表記のまま残す。
    private struct Affixes {
        let prefix: String
        let suffix: String
        let start: String
        let end: String

        init?(_ form: String, cache: inout [String: String]) {
            let text = form.folding(options: .widthInsensitive, locale: nil).filter { !$0.isWhitespace }
            func isAlphanumeric(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
            guard let first = text.firstIndex(where: isAlphanumeric),
                let last = text.lastIndex(where: isAlphanumeric),
                text[first...last].allSatisfy(isAlphanumeric)
            else { return nil }

            prefix = String(text[..<first])
            suffix = String(text[text.index(after: last)...])
            guard !prefix.isEmpty || !suffix.isEmpty,
                let start = Self.reading(of: prefix, cache: &cache),
                let end = Self.reading(of: suffix, cache: &cache)
            else { return nil }
            self.start = start
            self.end = end
        }

        private static func reading(of text: String, cache: inout [String: String]) -> String? {
            if let known = cache[text] { return known }
            let tokens = HaasJapaneseReading.tokens(in: text)
            guard tokens.allSatisfy({ $0.isJapanese && $0.hasReading }),
                tokens.map(\.surface).joined() == text
            else { return nil }
            let reading = HaasJapaneseReading.matchKey(tokens.map(\.reading).joined())
            cache[text] = reading
            return reading
        }

        func spelling(for kana: String) -> String? {
            let kana = kana.filter { !$0.isWhitespace && $0 != "・" }
            let key = HaasJapaneseReading.matchKey(kana)
            guard key.count == kana.count, key.count > start.count + end.count,
                matches(key.prefix(start.count), start, prefix),
                matches(key.suffix(end.count), end, suffix)
            else { return nil }
            return prefix + kana.dropFirst(start.count).dropLast(end.count) + suffix
        }

        private func matches(_ actual: Substring, _ expected: String, _ form: String) -> Bool {
            if actual == expected { return true }
            // 「会社」は複合語で「がいしゃ」とも読む。
            return form.hasSuffix("会社") && expected.hasSuffix("かいしゃ")
                && actual == expected.dropLast("かいしゃ".count) + "がいしゃ"
        }
    }
}
