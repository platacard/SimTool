import Foundation

/// Text on screen as a person reads it, for matching what a person — or an
/// agent — typed against it.
///
/// A formatted phone number, amount or date separates its groups with a
/// no-break or narrow no-break space (U+00A0, U+202F). Printed, it looks like
/// the space a person types, so `label: "+1 415 555 0100"` must find the
/// label `+1 415 555 0100` whichever spaces its formatter chose.
public enum AccessibilityText {
    /// `text` with every kind of space — Unicode's space separators, Zs —
    /// turned into a plain one (U+0020). Not `CharacterSet.whitespaces`: it
    /// counts the zero-width space, which reads as no space at all.
    public static func normalized(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 != " " && isSpace($0) }) else { return text }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(isSpace(scalar) ? " " : scalar)
        }
        return String(scalars)
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .spaceSeparator
    }

    /// Whether `text` is `query`, spaces aside: the match of a `label:` target.
    public static func equals(_ text: String?, _ query: String) -> Bool {
        guard let text else { return false }
        return text == query || normalized(text) == normalized(query)
    }

    /// Whether `text` contains `query`, case and spaces aside: the match of a
    /// `text:` target.
    public static func contains(_ text: String?, _ query: String) -> Bool {
        guard let text else { return false }
        return normalized(text).localizedCaseInsensitiveContains(normalized(query))
    }
}
