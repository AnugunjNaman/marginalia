import Foundation
import MarginaliaCore
import Testing
@testable import MarginaliaAI

@Suite struct EvidenceTests {
    static let paper = """
    # Attention Is All You Need

    ## Abstract
    Our model achieves 28.4 BLEU on the WMT 2014 English-to-German translation task, improving over the existing best results, including ensembles, by over 2 BLEU.

    ## 3 Model Architecture
    ### 3.2.1 Scaled Dot-Product Attention
    We suspect that for large values of $d_k$, the dot products grow large in magnitude, pushing the softmax function into regions where it has extremely small gradients [4]. To counteract this effect, we scale the dot products by $\\frac{1}{\\sqrt{d_k}}$.

    ## 5 Training
    We used the Adam optimizer [20] with $\\beta_1=0.9$, $\\beta_2=0.98$ and $\\epsilon=10^{-9}$. We trained for 100,000 steps or 12 hours. The loss fell by −3.2 points (Vaswani et al., 2017) while mem-
    ory use rose 1.5× on average, a **signi cant** cost at p < 0.05 and about 45\\% of the budget.

    ## 6 Results
    Our model achieves 28.4 BLEU on the WMT 2014 English-to-German translation task, improving over the existing best results. Accuracy stays in [0, 1] for each of the three supervised tasks.
    """
    let evidence = Evidence(paper)

    @Test(arguments: [
        "Our model achieves 28.4 BLEU on the WMT 2014 English-to-German translation task",
        "our MODEL achieves  28.4 BLEU\non the WMT 2014 English‑to‑German translation task",
        "achieves 28.4 BLEU on the WMT 2014 English-to-German trans-\nlation task",
        "the dot products grow large in magnitude, pushing the softmax function into regions where it has extremely small gradients. To counteract this effect",
        "for large values of d_k, the dot products grow large",
        "for large values of dₖ, the dot products grow large",
        "We used the Adam optimizer with β1=0.9, β2=0.98 and ϵ=10^-9.",
        "We used the Adam optimizer [20] with \\beta_1 = 0.9, \\beta_2 = 0.98",
        "We trained for 100000 steps or 12 hours",
        "We trained for $100{,}000$ steps or 12 hours",
        "The loss fell by -3.2 points while memory use rose 1.5x on average",
        "memory use rose 1.5× on average, a significant cost at p < 0.05 and about 45% of the budget",
        "memory use rose 1.5$\\times$ on average, a signiﬁcant cost at $p<0.05$",
        "We trained for 𝟏𝟎𝟎,𝟎𝟎𝟎 steps or 12 hours",
        "“Accuracy stays in [0, 1] for each of the three supervised tasks.”",
        "Accuracy stays in [0, 1] for each of three supervised tasks",
        "Our model achieves 28.4 BLEU on the WMT 2014 English-to-German translation task … over the existing best results",
    ]) func passes(_ quote: String) { #expect(evidence.find(quote) != nil) }

    @Test(arguments: [
        "Our model achieves 28.5 BLEU on the WMT 2014 English-to-German translation task",
        "Our model achieves 284 BLEU on the WMT 2014 English-to-German translation task",
        "Our model achieves 28 BLEU on the WMT 2014 English-to-German translation task",
        "Our model achieves 28.4 BLEU on the WMT 2015 English-to-German translation task",
        "Our model achieves BLEU on the WMT 2014 English-to-German translation task",
        "Our model achieves 28.4 28.4 BLEU on the WMT 2014 English-to-German translation task",
        "by over 3 BLEU, including ensembles",
        "We trained for 10,000 steps or 12 hours",
        "We trained for 100,000 steps or 12.0 hours",
        "We trained for 100.000 steps or 12 hours",
        "The loss fell by 3.2 points while memory use rose 1.5x on average",
        "The loss fell by +3.2 points while memory use rose 1.5x on average",
        "a significant cost at p > 0.05 and about 45% of the budget",
        "a significant cost at p < 0.05 and about 45 of the budget",
        "β2=0.98 and ϵ=10^-8. We trained for",
        "β2=0.98 and ϵ=10^9. We trained for",
        "We used the Adam optimizer [21] with β1=0.9",
        "Accuracy stays in [0, 2] for each of the three supervised tasks",
        "Accuracy stays in [0, 1] for each of the four supervised tasks",
        "Accuracy stays in [0, 1] for each of the three unsupervised tasks",
        "an insignificant cost at p < 0.05 and about 45% of the budget",
        "Our model never achieves 28.4 BLEU on the WMT 2014 English-to-German translation task",
        "Our model achieves 28.4 BLEU … 12 hours",
        "Our model achieves 28.4 BLEU on the WMT 2014 … We trained for 100,000 steps or 12 hours",
        "28.4 BLEU", "", "...", "achieves", "ur model achieves 28.4 BLEU on the",
        "This sentence is not in the source at all",
    ]) func fails(_ quote: String) { #expect(evidence.find(quote) == nil) }

    @Test func everyChangedNumberFails() {
        let quote = "Our model achieves 28.4 BLEU on the WMT 2014 English-to-German translation task, improving over the existing best results, including ensembles, by over 2 BLEU"
        #expect(evidence.find(quote) != nil)
        let digits = quote.indices.filter { quote[$0].isNumber }
        for index in digits {
            for digit in "0123456789" where digit != quote[index] {
                #expect(evidence.find(quote.replacingCharacters(in: index...index, with: String(digit))) == nil)
            }
            #expect(evidence.find(quote.replacingCharacters(in: index...index, with: "")) == nil)
            #expect(evidence.find(quote.replacingCharacters(in: index...index, with: "\(quote[index])1")) == nil)
            #expect(evidence.find(quote.replacingCharacters(in: index...index, with: "\(quote[index]).")) == nil || index == digits.last || quote[quote.index(after: index)] == " " || quote[quote.index(after: index)] == ".")
        }
    }

    @Test func sections() {
        #expect(evidence.find("the dot products grow large in magnitude")?.section == "3.2.1 Scaled Dot-Product Attention")
        #expect(evidence.find("Our model achieves 28.4 BLEU on the WMT")?.section == "Abstract")
        #expect(evidence.find("Our model achieves 28.4 BLEU on the WMT", hint: "Results")?.section == "6 Results")
        #expect(evidence.find("Our model achieves 28.4 BLEU on the WMT", hint: "Nowhere")?.section == "Abstract")
        let priced = Evidence("Training cost was \\$5.6 million in total, or about \\$2 per hour.")
        #expect(priced.find("Training cost was $5.6 million in total") != nil && priced.find("Training cost was $5.8 million in total") == nil)
        let dotted = Evidence("ReAct works better than the Act-only baseline where `Thought: …` step is removed. Nothing else changed.")
        #expect(dotted.find("works better than the `Act`-only baseline where `Thought: …` step is removed.") != nil, "the dots are the source's own")
        #expect(Summary.readable("| GPT-3 (LoRA) | 4.7M | 73.4 |") == "GPT-3 (LoRA) · 4.7M · 73.4" && Summary.readable("a | b in words") == "a | b in words")
        let untitled = Evidence("# A Title\n\nWords before any heading are here.\n\n```\n# not a heading\n```\nThen some more text follows.")
        #expect(untitled.find("Words before any heading are here")! == .init(section: nil))
        #expect(untitled.find("Then some more text follows")! == .init(section: nil))
    }

    @Test func otherScriptsAndMarkup() {
        let evidence = Evidence("Das naïve Modell von Müller &amp; Söhne erreicht <b>93,5</b> % auf dem [Testset](https://a.b/c_1) mit *drei* Läufen.\n\n我们的模型在测试集上达到了 91.2 的准确率。")
        #expect(evidence.find("Das naive Modell von Müller & Söhne erreicht 93,5 % auf dem Testset mit drei Läufen") != nil)
        #expect(evidence.find("Das naive Modell von Müller & Söhne erreicht 93,6 % auf dem Testset") == nil)
        #expect(evidence.find("我们的模型在测试集上达到了 91.2 的准确率") == nil, "too few separate words to prove much")
        #expect(evidence.find("我们的模型在测试集上达到了 91.2 的准确率", minimumWords: 3) != nil)
        #expect(evidence.find("我们的模型在测试集上达到了 91.3 的准确率", minimumWords: 3) == nil)
    }

    @Test func citationsMayBeDroppedButNotChanged() {
        let evidence = Evidence("Relative positions [3, 7–9] help translation (Shaw et al., 2018; Dai and Yang, 2019) in every setting (up to 2019 tokens) we tried (see Table 2).")
        #expect(evidence.find("Relative positions help translation in every setting") != nil)
        #expect(evidence.find("Relative positions [3, 7-9] help translation (Shaw et al., 2018; Dai and Yang, 2019) in every setting") != nil)
        #expect(evidence.find("Relative positions [3, 7-8] help translation in every setting") == nil)
        #expect(evidence.find("help translation (Shaw et al., 2017; Dai and Yang, 2019) in every setting") == nil)
        #expect(evidence.find("in every setting we tried") == nil, "a remark in brackets is not a citation")
    }

    @Test func isFastOnLongText() {
        let evidence = Evidence(String(repeating: Self.paper + "\n\n", count: 150))
        let clock = ContinuousClock()
        let time = clock.measure { #expect(evidence.find("This sentence with 12 words is not in the source at all") == nil) }
        #expect(time < .seconds(5))
    }
}
