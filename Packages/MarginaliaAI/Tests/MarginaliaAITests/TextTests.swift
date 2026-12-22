import Foundation
import Testing
@testable import MarginaliaAI

@Suite struct JSONTests {
    static let sample = #"{"a":"x \"q\" \\ \/ \u00e9 \ud83d\ude80 – 漢","n":[1,-2,3.5,1e-4],"o":{"t":true,"f":false,"z":null},"e":[],"s":""}"#

    @Test func roundTrip() throws {
        let value = try #require(JSON(Data(Self.sample.utf8)))
        #expect(value["a"]?.string == "x \"q\" \\ / é 🚀 – 漢")
        #expect(value["n"] == [1, -2, .double(3.5), .double(0.0001)] && value["o"]?["z"]?.isNull == true)
        #expect(JSON(value.data) == value)
        let foundation = try #require(JSONSerialization.jsonObject(with: value.data) as? NSDictionary)
        #expect(foundation == (try JSONSerialization.jsonObject(with: Data(Self.sample.utf8)) as? NSDictionary))
        let odd: JSON = ["k\u{1}\n\u{7F}": "\u{0}\u{1F}\t\r\"\\"]
        #expect((try JSONSerialization.jsonObject(with: odd.data) as? [String: String]) == ["k\u{1}\n\u{7F}": "\u{0}\u{1F}\t\r\"\\"])
    }

    @Test(arguments: ["", "{", "[1,2", "{\"a\":1,}", "{\"a\" 1}", "{\"a\":tru}", "{} x", "nul", "{\"a\":\"b}", "01x"]) func strictRejects(_ text: String) {
        #expect(JSON(Data(text.utf8)) == nil)
    }

    @Test func everyPrefix() throws {
        let bytes = Array(Self.sample.utf8)
        let whole = try #require(JSON.partial(Self.sample))
        #expect(whole.isComplete)
        func grows(_ early: JSON, into late: JSON) -> Bool {
            switch (early, late) {
            case (.string(let a), .string(let b)): b.hasPrefix(a) || a.isEmpty
            case (.array(let a), .array(let b)): a.count <= b.count && zip(a, b).allSatisfy(grows)
            case (.object(let a), .object(let b)): a.count <= b.count && zip(a, b).allSatisfy { $0.key == $1.key && grows($0.value, into: $1.value) }
            default: early == late
            }
        }
        for length in 1..<bytes.count {
            let text = String(decoding: bytes[..<length], as: UTF8.self)
            guard String(validating: bytes[..<length], as: UTF8.self) != nil else { continue }
            let part = try #require(JSON.partial(text))
            #expect(!part.isComplete && grows(part.value, into: whole.value), "\(text)")
        }
        #expect(JSON.partial("no object here") == nil)
        #expect(JSON.partial("```json\n{\"a\": 12}\n``` thanks")?.isComplete == true)
        #expect(JSON.partial("{\"a\": 1")?.value == .object([]), "1 may become 12")
    }

    @Test func sseLineEndings() {
        for newline in ["\n", "\r\n", "\r"] {
            var reader = SSEReader(), last: UInt8 = 0, found: [String] = []
            for byte in [": hello", "event: x", "data: one", "data:two", "", "id: 3", "", "data: last"].joined(separator: newline).utf8 {
                if let data = reader.read(byte, after: last) { found.append(String(decoding: data, as: UTF8.self)) }
                last = byte
            }
            #expect(found == ["one\ntwo"])
        }
    }
}

@Suite struct BudgetTests {
    @Test func dropsAppendixThenMiddle() {
        let body = (1...400).map { "Sentence number \($0) of the body.\n" }.joined()
        let text = "# Title\n\n## 1 Start\nOpening.\n" + body + "## 6 Conclusion\nClosing.\n\n## A Proofs\n" + (1...400).map { "Lemma \($0) holds.\n" }.joined()
        let size = Budget.tokens(text)
        #expect(Budget.fit(text, tokens: size).text == text && Budget.fit(text, tokens: size).note == nil)

        let lighter = Budget.fit(text, tokens: size - 500)
        #expect(lighter.text.contains("Lemma 1 holds") && !lighter.text.contains("Lemma 400 ") && lighter.text.contains("Sentence number 200 ") && lighter.note?.contains("appendix") == true)
        #expect(lighter.note?.contains("middle") == false)

        let small = Budget.fit(text, tokens: 1_500)
        #expect(!small.text.contains("Lemma") && small.text.contains("Opening.") && small.text.contains("Closing.") && !small.text.contains("Sentence number 250 "))
        #expect(small.note?.contains("middle") == true && Budget.tokens(small.text) <= 1_600)
        #expect(small.text.components(separatedBy: "left out here").count == 3)
    }

    @Test func handlesTextWithoutLineBreaks() {
        let text = String(repeating: "word ", count: 20_000)
        let fitted = Budget.fit(text, tokens: 5_000)
        #expect(Budget.tokens(fitted.text) <= 5_100 && fitted.note != nil)
        #expect(Budget.tokens(Budget.clip(text, tokens: 300)) <= 320)
        #expect(Budget.clip("short", tokens: 300) == "short")
    }
}
