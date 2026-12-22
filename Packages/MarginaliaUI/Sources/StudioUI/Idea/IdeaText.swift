import Foundation
import MarginaliaCore

extension Reference {
    var shortCitation: String {
        let surnames = authors.map { $0.split(separator: " ").last.map(String.init) ?? $0 }
        let who = switch surnames.count {
        case 0: title
        case 1: surnames[0]
        case 2: "\(surnames[0]) and \(surnames[1])"
        default: "\(surnames[0]) et al."
        }
        return year.map { "\(who), \($0)" } ?? who
    }
    var byline: String {
        let who = authors.count > 3 ? "\(authors[0]) and \(authors.count - 1) others" : authors.formatted(.list(type: .and))
        return [who, year.map(String.init)].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ", ")
    }
}

extension IdeaDraft {
    static func runs(_ points: [Point]) -> [[Point]] {
        points.reduce(into: []) { runs, point in
            if runs.last?.last?.origin == point.origin { runs[runs.count - 1].append(point) } else { runs.append([point]) }
        }
    }

    var markdown: String {
        var lines = ["# \(title)", "", pitch]
        func section(_ name: String, _ body: [String]) { if !body.isEmpty { lines += ["", "## \(name)", ""] + body } }
        let numbers = Dictionary(references.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { first, _ in first })
        func bullets(_ points: [Point]) -> [String] {
            points.map { point in
                let cited = point.referenceIDs.compactMap { numbers[$0].map { "[\($0)]" } }.joined()
                return "- \(point.text)" + (cited.isEmpty ? "" : " " + cited) + (point.origin == .ai ? " *(added by AI)*" : "")
            }
        }
        section("Problem", bullets(problem))
        section("Approach", bullets(approach))
        section("Closest Prior Work", priorWork.map { work in
            let name = references.first { $0.id == work.referenceID }.map { "\($0.title) [\(numbers[$0.id]!)]" } ?? "Earlier work"
            return "- **\(name)** What it does: \(work.relation) How this differs: \(work.difference)"
        })
        section("How to Test It", bullets(experiments))
        section("Open Questions", bullets(openQuestions))
        section("References", references.enumerated().map { "\($0 + 1). \($1.title). \($1.byline)." + ($1.url.map { " \($0.absoluteString)" } ?? "") })
        return lines.joined(separator: "\n") + "\n"
    }
}

extension Stage {
    var ideaProgress: String { self == .transcript ? "Turning your recording into text" : "Writing it up" }
}
