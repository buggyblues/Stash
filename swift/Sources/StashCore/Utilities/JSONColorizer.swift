import Foundation

/// Splits a JSON document into coloured tokens.
public enum JSONColorizer {
    /// A coloured fragment of a JSON document.
    public struct Fragment: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case key
            case string
            case number
            case boolean
            case null
            case punctuation
        }

        public var kind: Kind
        public var text: String

        public init(kind: Kind, text: String) {
            self.kind = kind
            self.text = text
        }
    }

    /// Tokenizes a JSON document.
    public static func tokenize(_ json: String) -> [Fragment] {
        var fragments: [Fragment] = []
        let segments = splitQuotedSegments(json)

        for (index, segment) in segments.enumerated() {
            if segment.isQuoted {
                let next = index + 1
                let key = next < segments.count && !segments[next].isQuoted
                    && segments[next].text.first(where: { !$0.isWhitespace }) == ":"
                fragments.append(Fragment(kind: key ? .key : .string, text: segment.text))
                continue
            }

            // Split the non quoted part into literals and punctuation.
            var buffer = ""

            func flush() {
                if !buffer.isEmpty {
                    fragments.append(Fragment(kind: classify(buffer), text: buffer))
                    buffer = ""
                }
            }

            for character in segment.text {
                if character.isLetter || character.isNumber || character == "." || character == "-" || character == "+" {
                    buffer.append(character)
                } else {
                    flush()
                    fragments.append(Fragment(kind: .punctuation, text: String(character)))
                }
            }
            flush()
        }

        return fragments
    }

    private static func classify(_ literal: String) -> Fragment.Kind {
        switch literal {
        case "true", "false": return .boolean
        case "null": return .null
        default: break
        }
        if literal.range(of: "^\\d+\\.?\\d*$", options: .regularExpression) != nil {
            return .number
        }
        return .punctuation
    }

    private struct Segment {
        let text: String
        let isQuoted: Bool
    }

    /// Splits the document into quoted and non quoted parts.
    private static func splitQuotedSegments(_ json: String) -> [Segment] {
        var segments: [Segment] = []
        var current = ""
        var index = json.startIndex

        while index < json.endIndex {
            let character = json[index]
            if character == "\"" {
                // Consume the whole quoted string, honouring escapes.
                var quoted = "\""
                index = json.index(after: index)
                while index < json.endIndex {
                    let next = json[index]
                    quoted.append(next)
                    index = json.index(after: index)
                    if next == "\\" {
                        if index < json.endIndex {
                            quoted.append(json[index])
                            index = json.index(after: index)
                        }
                        continue
                    }
                    if next == "\"" { break }
                }
                if !current.isEmpty {
                    segments.append(Segment(text: current, isQuoted: false))
                    current = ""
                }
                segments.append(Segment(text: quoted, isQuoted: true))
                continue
            }
            current.append(character)
            index = json.index(after: index)
        }

        if !current.isEmpty {
            segments.append(Segment(text: current, isQuoted: false))
        }
        return segments
    }
}
