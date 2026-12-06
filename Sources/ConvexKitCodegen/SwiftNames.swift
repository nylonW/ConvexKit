/// Turning names from a Convex deployment into Swift identifiers.
enum SwiftNames {
    /// Words that need backticks to be used as identifiers.
    private static let keywords: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class",
        "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout",
        "internal", "is", "let", "nil", "operator", "private", "precedencegroup", "protocol",
        "public", "repeat", "rethrows", "return", "self", "Self", "static", "struct", "subscript",
        "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
        "Type", "Protocol",
    ]

    /// Type names the generated code refers to, which a generated type must
    /// not hide.
    static let reservedTypeNames: Set<String> = [
        "Any", "Array", "Bool", "CaseIterable", "Codable", "CodingKeys", "ConvexKit", "ConvexNull",
        "ConvexValue", "Data", "Decoder", "DecodingError", "Dictionary", "Doc", "Double", "Encoder",
        "Foundation", "Hashable", "Id", "Identifiable", "Int64", "NoArgs", "Optional", "Self",
        "Sendable", "String", "Swift", "Tables", "Type",
    ]

    /// Splits a name into words at anything that isn't a letter or a digit,
    /// and at lowercase-to-uppercase boundaries.
    private static func words(_ name: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in name {
            if character.isLetter || character.isNumber {
                if let previous, previous.isLowercase, character.isUppercase, !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                current.append(character)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
            previous = character
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static func capitalized(_ word: String) -> String {
        word.prefix(1).uppercased() + word.dropFirst()
    }

    private static func lowercasedFirst(_ word: String) -> String {
        word.prefix(1).lowercased() + word.dropFirst()
    }

    /// A type name: `"send-many"` becomes `SendMany`.
    static func typeName(_ name: String) -> String {
        var result = words(name).map(capitalized).joined()
        if result.isEmpty { result = "Value" }
        if result.first!.isNumber { result = "_" + result }
        if reservedTypeNames.contains(result) { result += "Value" }
        return result
    }

    /// The name of a property, function reference or module, kept as it is
    /// whenever it's already a valid identifier.
    static func memberName(_ name: String) -> String {
        escaped(isIdentifier(name) ? name : camelCased(name))
    }

    /// The name of an enum case: `"in-progress"` becomes `inProgress`.
    static func caseName(_ name: String) -> String {
        escaped(isIdentifier(name) && name.first!.isLowercase ? name : camelCased(name))
    }

    /// The name of an enum case for a number literal: `2` becomes `_2`,
    /// `0.5` becomes `_0_5` and `-1` becomes `minus1`.
    static func caseName(number: Double) -> String {
        var text = literal(number: number)
        var prefix = "_"
        if text.hasPrefix("-") {
            text.removeFirst()
            prefix = "minus"
        }
        return prefix + String(text.compactMap { $0 == "." ? "_" : $0 == "+" ? nil : $0 })
    }

    /// A Swift number literal for `number`, without a fraction when it's a
    /// whole number.
    static func literal(number: Double) -> String {
        if number == number.rounded(), abs(number) < 1e15 {
            return String(Int64(number))
        }
        return "\(number)"
    }

    private static func camelCased(_ name: String) -> String {
        let words = words(name)
        var result = (words.first.map(lowercasedFirst) ?? "") + words.dropFirst().map(capitalized).joined()
        if result.isEmpty { result = "empty" }
        if result.first!.isNumber { result = "_" + result }
        return result
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } && name != "_"
    }

    private static func escaped(_ name: String) -> String {
        keywords.contains(name) ? "`\(name)`" : name
    }

    /// A name without the backticks `escaped` put around it.
    static func unescaped(_ name: String) -> String {
        name.hasPrefix("`") ? String(name.dropFirst().dropLast()) : name
    }

    /// A Swift string literal for `text`.
    static func literal(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if scalar.value < 0x20 {
                    result += "\\u{\(String(scalar.value, radix: 16))}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}

/// Hands out names that are unique within one scope.
struct NameScope {
    private var used: Set<String> = []

    mutating func unique(_ name: String) -> String {
        var candidate = name
        var suffix = 2
        while used.contains(candidate) {
            candidate = "\(name)\(suffix)"
            suffix += 1
        }
        used.insert(candidate)
        return candidate
    }
}
