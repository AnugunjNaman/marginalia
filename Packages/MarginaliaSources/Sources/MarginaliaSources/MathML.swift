import Foundation
import SwiftSoup

/// Extracts LaTeX from `alttext` or `<annotation>`, falling back to MathML conversion.
enum MathML {
    static func tex(_ math: Element) -> String {
        let alt = math.attribute("alttext")
        if !alt.isEmpty { return alt }
        if let source = math.descendants(["annotation"]).first(where: { $0.attribute("encoding").contains("tex") }), let text = try? source.text(), !text.isEmpty { return text }
        return build(math)
    }

    private static func build(_ element: Element) -> String {
        let parts = element.childElements.filter { !$0.tagNameNormal().hasPrefix("annotation") }
        func part(_ i: Int) -> String { parts.indices.contains(i) ? build(parts[i]) : "" }
        func group(_ i: Int) -> String { "{" + part(i) + "}" }
        switch element.tagNameNormal() {
        case "mi", "mn", "mo":
            let text = element.ownPlainText
            if let name = names[text] { return name + " " }
            return element.tagNameNormal() == "mi" && text.count > 1 ? "\\mathrm{\(text)}" : text
        case "mtext", "ms": return "\\text{" + element.ownPlainText + "}"
        case "mfrac": return "\\frac" + group(0) + group(1)
        case "msqrt": return "\\sqrt{" + parts.map(build).joined() + "}"
        case "mroot": return "\\sqrt[" + part(1) + "]" + group(0)
        case "msup": return part(0) + "^" + group(1)
        case "msub": return part(0) + "_" + group(1)
        case "msubsup", "munderover": return part(0) + "_" + group(1) + "^" + group(2)
        case "munder": return part(0) + "_" + group(1)
        case "mover":
            let mark = part(1).trimmingCharacters(in: .whitespaces)
            if let accent = ["^": "\\hat", "ˆ": "\\hat", "~": "\\tilde", "˜": "\\tilde", "¯": "\\bar", "‾": "\\overline", "→": "\\vec", "\\to": "\\vec", "˙": "\\dot"][mark] { return accent + group(0) }
            return part(0) + "^" + group(1)
        case "mtable": return "\\begin{matrix}" + parts.map(build).joined(separator: " \\\\ ") + "\\end{matrix}"
        case "mtr", "mlabeledtr": return parts.map(build).joined(separator: " & ")
        case "mspace": return " "
        case "mphantom": return ""
        default: return parts.map(build).joined()
        }
    }

    private static let names: [String: String] = [
        "α": "\\alpha", "β": "\\beta", "γ": "\\gamma", "δ": "\\delta", "ε": "\\epsilon", "ϵ": "\\epsilon", "ζ": "\\zeta", "η": "\\eta", "θ": "\\theta",
        "ι": "\\iota", "κ": "\\kappa", "λ": "\\lambda", "μ": "\\mu", "ν": "\\nu", "ξ": "\\xi", "π": "\\pi", "ρ": "\\rho", "σ": "\\sigma", "τ": "\\tau",
        "φ": "\\phi", "ϕ": "\\phi", "χ": "\\chi", "ψ": "\\psi", "ω": "\\omega", "Γ": "\\Gamma", "Δ": "\\Delta", "Θ": "\\Theta", "Λ": "\\Lambda",
        "Σ": "\\Sigma", "Φ": "\\Phi", "Ψ": "\\Psi", "Ω": "\\Omega", "Π": "\\Pi", "∑": "\\sum", "∏": "\\prod", "∫": "\\int", "∂": "\\partial", "∇": "\\nabla",
        "∞": "\\infty", "≤": "\\leq", "≥": "\\geq", "≠": "\\neq", "≈": "\\approx", "∼": "\\sim", "∈": "\\in", "∉": "\\notin", "⊂": "\\subset", "⊆": "\\subseteq",
        "∪": "\\cup", "∩": "\\cap", "→": "\\to", "←": "\\leftarrow", "⇒": "\\Rightarrow", "↦": "\\mapsto", "×": "\\times", "⋅": "\\cdot", "·": "\\cdot",
        "±": "\\pm", "∀": "\\forall", "∃": "\\exists", "ℝ": "\\mathbb{R}", "𝔼": "\\mathbb{E}", "∥": "\\|", "‖": "\\|", "⟨": "\\langle", "⟩": "\\rangle",
        "−": "-", "…": "\\ldots", "⋯": "\\cdots", "⊙": "\\odot", "⊗": "\\otimes", "⊕": "\\oplus", "{": "\\{", "}": "\\}", "%": "\\%",
        "\u{2061}": "", "\u{2062}": "", "\u{2063}": ",", "\u{2064}": "",
    ]
}
