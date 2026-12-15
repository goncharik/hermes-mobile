import Testing

@testable import HermesKit

/// `QuoteComposer`: the blockquote formatting and the draft insert rules behind the Quote
/// menu item and the Quote action-bar button.
@Suite struct QuoteComposerTests {
  // MARK: blockquote

  @Test func oneLine() {
    #expect(QuoteComposer.blockquote("Use the cache.") == "> Use the cache.")
  }

  @Test func severalLinesWithAnEmptyLineInside() {
    #expect(
      QuoteComposer.blockquote("First line\nSecond line\n\nAfter the gap")
        == "> First line\n> Second line\n>\n> After the gap"
    )
  }

  @Test func surroundingWhitespaceAndNewlinesAreTrimmed() {
    #expect(QuoteComposer.blockquote("\n\n  Some text\nmore  \n \n") == "> Some text\n> more")
  }

  @Test func blankInputGivesNil() {
    #expect(QuoteComposer.blockquote("") == nil)
    #expect(QuoteComposer.blockquote("   ") == nil)
    #expect(QuoteComposer.blockquote(" \n\t\n ") == nil)
  }

  // MARK: inserting

  @Test func insertIntoAnEmptyDraft() {
    #expect(QuoteComposer.inserting("> q", into: "") == "> q\n\n")
  }

  @Test func insertIntoAWhitespaceOnlyDraft() {
    #expect(QuoteComposer.inserting("> q", into: "  \n \n") == "> q\n\n")
  }

  @Test func appendToADraftWithNoTrailingNewline() {
    #expect(QuoteComposer.inserting("> q", into: "Hello") == "Hello\n\n> q\n\n")
  }

  @Test func appendToADraftWithOneTrailingNewline() {
    #expect(QuoteComposer.inserting("> q", into: "Hello\n") == "Hello\n\n> q\n\n")
  }

  @Test func appendToADraftWithSeveralTrailingNewlines() {
    #expect(QuoteComposer.inserting("> q", into: "Hello\n\n\n\n") == "Hello\n\n> q\n\n")
  }

  @Test func existingTextIsKeptInOrder() {
    let draft = "Line one\n\nLine two"
    #expect(QuoteComposer.inserting("> q", into: draft) == "Line one\n\nLine two\n\n> q\n\n")
  }
}
