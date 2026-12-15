import Foundation

/// Quoting an agent reply into the composer: the text-selection "Quote" item on agent prose
/// and the whole-reply Quote button in the action bar both land here (`ChatFeature.quoteText`
/// / `.quoteRow`). Pure string work, no UIKit.
public enum QuoteComposer {
  /// `text` as a Markdown blockquote: surrounding whitespace and newlines trimmed, then every
  /// line prefixed with `"> "` — an empty line inside becomes a bare `">"` so the quote stays
  /// one block. Blank or whitespace-only input → `nil` (nothing to quote).
  public static func blockquote(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return trimmed
      .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { line in
        return line.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> " + line
      }
      .joined(separator: "\n")
  }

  /// The draft with `quote` appended. An empty or whitespace-only draft is replaced by
  /// `quote + "\n\n"`; otherwise the draft's trailing newlines collapse to exactly one blank
  /// line before the quote, and `"\n\n"` follows it so the user types below. Existing text is
  /// never replaced or reordered.
  public static func inserting(_ quote: String, into draft: String) -> String {
    guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return quote + "\n\n"
    }
    var head = Substring(draft)
    while head.last?.isNewline == true { head = head.dropLast() }
    return head + "\n\n" + quote + "\n\n"
  }
}
