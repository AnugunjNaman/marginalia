/// Provider-agnostic structured output schema (all object properties are required; optional values use `["string", "null"]`).
indirect enum Schema: Sendable {
    case text(String = "")
    case optionalText(String = "")
    case oneOf([String], String = "")
    case list(Schema, String = "", max: Int? = nil)
    case object([(name: String, schema: Schema)], String = "")

    enum Dialect: Sendable {
        /// Rejects `maxItems`, so list bounds are folded into `description`.
        case anthropic
        case openAI, gemini
    }

    func json(_ dialect: Dialect) -> JSON {
        var members: [JSON.Member] = []
        func add(_ key: String, _ value: JSON) { members.append(.init(key: key, value: value)) }
        func describe(_ text: String) { if !text.isEmpty { add("description", .string(text)) } }
        switch self {
        case .text(let note):
            add("type", "string"); describe(note)
        case .optionalText(let note):
            add("type", ["string", "null"]); describe(note)
        case .oneOf(let values, let note):
            add("type", "string"); add("enum", .array(values.map(JSON.string))); describe(note)
        case .list(let items, let note, let max):
            add("type", "array")
            if let max, dialect == .anthropic {
                describe((note.isEmpty ? "" : note + " ") + "At most \(max) items.")
            } else {
                describe(note)
                if let max { add("maxItems", .int(max)) }
            }
            add("items", items.json(dialect))
        case .object(let properties, let note):
            add("type", "object"); describe(note)
            add("properties", .object(properties.map { .init(key: $0.name, value: $0.schema.json(dialect)) }))
            add("required", .array(properties.map { .string($0.name) }))
            add("additionalProperties", false)
        }
        return .object(members)
    }
}

extension Schema {
    static let summary = Schema.object([
        ("tldr", .text("One plain sentence.")),
        ("coreIdea", .text("How it works.")),
        ("contributions", .list(.text(), "What is new compared with earlier work.", max: 6)),
        // Keep `section` last: Claude may terminate arrays early when items end with long free text.
        ("results", .list(.object([
            ("claim", .text("The finding, with its numbers and conditions.")),
            ("quote", .optionalText("8 to 40 words copied exactly from the source that show the claim. null if there are none.")),
            ("section", .text("Heading of the section the quote is in, or empty.")),
        ]), max: 6)),
        ("limitations", .list(.text(), max: 5)),
        ("tags", .list(.text(), "Lowercase topics.", max: 5)),
        ("keyTerms", .list(.text(), "Names and terms as written in the source.", max: 15)),
    ])

    static let relevance = Schema.object([
        ("level", .oneOf(["strong", "some", "little"])),
        ("headline", .text("One sentence.")),
        ("uses", .list(.object([
            ("text", .text("One concrete use.")),
            ("relatedItemIDs", .list(.text(), "IDs of the passages this builds on.")),
        ]), max: 4)),
    ])

    static let queries = Schema.object([("queries", .list(.text(), max: 6))])

    static let idea: Schema = {
        let points = Schema.list(.object([
            ("text", .text()),
            ("origin", .oneOf(["yours", "ai"])),
            ("quote", .optionalText("For yours: the researcher's exact words that say this. For ai: null.")),
            ("referenceIDs", .list(.text(), "IDs from the candidate list.")),
        ]), max: 8)
        return .object([
            ("title", .text("Short and specific.")),
            ("pitch", .text("Two or three sentences.")),
            ("problem", points),
            ("approach", points),
            ("priorWork", .list(.object([
                ("relation", .text("What that work already does.")),
                ("difference", .text("How this idea differs.")),
                ("referenceID", .text("ID from the candidate list.")),
            ]), max: 8)),
            ("experiments", points),
            ("openQuestions", points),
        ])
    }()
}
