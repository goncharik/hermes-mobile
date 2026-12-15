import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// Quoting an agent reply into the composer: `.quoteText` (a selected passage) and
/// `.quoteRow(id:)` (the whole reply) write a blockquote into the draft and raise the #187
/// focus request with the `.quote` reason — which, unlike a new-chat request, focuses a chat
/// that is not pristine. Composer-only: no wire traffic, the queue is untouched.
@MainActor
struct ChatQuoteTests {
  private let conn = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")
  private let replyID = UUID(uuidString: "00000000-0000-0000-0000-0000000000aa")!
  private let emptyID = UUID(uuidString: "00000000-0000-0000-0000-0000000000bb")!

  /// A resumed chat with a finished exchange — not a pristine new chat.
  private func chatWithReply() -> ChatFeature.State {
    var state = ChatFeature.State(connection: conn, resumeStoredID: "stored123")
    state.liveSessionID = "live123"
    state.storedSessionID = "stored123"
    state.status = .ready
    state.transcript = [
      ChatRow(id: UUID(), kind: .message(role: .user, text: "Question?", isComplete: true)),
      ChatRow(
        id: replyID,
        kind: .message(role: .assistant, text: "Answer line one.\n\nAnswer line two.", isComplete: true)
      ),
      ChatRow(id: emptyID, kind: .message(role: .assistant, text: "", isComplete: true)),
    ]
    return state
  }

  @Test func quoteTextWritesTheBlockquoteAndFocusesANonPristineChat() async {
    let initial = chatWithReply()
    #expect(!initial.isPristineNewChat)
    let store = TestStore(initialState: initial) { ChatFeature() }

    await store.send(.quoteText("  Answer line one.\n")) {
      $0.composerText = "> Answer line one.\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    #expect(store.state.composerFocusToken == 1)
  }

  @Test func twoQuotesInARowLandInOrderWithAFreshTokenEach() async {
    let store = TestStore(initialState: chatWithReply()) { ChatFeature() }

    await store.send(.quoteText("first")) {
      $0.composerText = "> first\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    #expect(store.state.composerFocusToken == 1)
    await store.send(.quoteText("second")) {
      $0.composerText = "> first\n\n> second\n\n"
      $0.composerFocusRequestSerial = 2
      $0.composerFocusRequest = 2
    }
    #expect(store.state.composerFocusToken == 2)
  }

  @Test func quoteAppendsAfterTypedDraft() async {
    var initial = chatWithReply()
    initial.composerText = "My question about this:\n"
    let store = TestStore(initialState: initial) { ChatFeature() }

    await store.send(.quoteText("a point")) {
      $0.composerText = "My question about this:\n\n> a point\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
  }

  @Test func blankTextDoesNothing() async {
    let store = TestStore(initialState: chatWithReply()) { ChatFeature() }

    await store.send(.quoteText(""))
    await store.send(.quoteText(" \n\t "))
    #expect(store.state.composerFocusToken == nil)
  }

  @Test func quoteRowUsesTheRowsCopyText() async {
    let initial = chatWithReply()
    let copyText = initial.transcript[id: replyID]!.copyText
    let store = TestStore(initialState: initial) { ChatFeature() }

    await store.send(.quoteRow(id: replyID)) {
      $0.composerText = QuoteComposer.blockquote(copyText)! + "\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    #expect(store.state.composerText == "> Answer line one.\n>\n> Answer line two.\n\n")
    #expect(store.state.composerFocusToken == 1)
  }

  @Test func quoteRowOfAnUnknownIDOrAnEmptyRowDoesNothing() async {
    let store = TestStore(initialState: chatWithReply()) { ChatFeature() }

    await store.send(.quoteRow(id: UUID()))
    await store.send(.quoteRow(id: emptyID))
    #expect(store.state.composerFocusToken == nil)
  }

  /// Mid-turn, mid-recording: only the draft and the focus request change — no gateway call
  /// (the test gateway is unimplemented and would fail the test), the queue is untouched.
  @Test func quoteWhileATurnRunsTouchesOnlyTheComposer() async {
    var initial = chatWithReply()
    initial.isSending = true
    initial.recording = .recording
    initial.queuedPrompts = [QueuedPrompt(id: UUID(), text: "queued follow-up")]
    let store = TestStore(initialState: initial) { ChatFeature() }

    await store.send(.quoteText("partial")) {
      $0.composerText = "> partial\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    #expect(store.state.queuedPrompts.map(\.text) == ["queued follow-up"])
    #expect(store.state.isSending)
    #expect(store.state.composerFocusToken == 1)
  }

  /// A standing prompt card: the text lands, but the composer does not take focus.
  @Test func quoteUnderAPendingCardLandsWithoutFocus() async {
    var initial = chatWithReply()
    initial.present(.approval(ApprovalRequest(command: "rm -rf /tmp/x")))
    let store = TestStore(initialState: initial) { ChatFeature() }

    await store.send(.quoteText("careful")) {
      $0.composerText = "> careful\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    #expect(store.state.composerFocusToken == nil)
  }

  /// A raised card clears a pending quote focus request, as it does a new-chat one.
  @Test func aCardRaisedAfterAQuoteClearsTheRequest() {
    var state = chatWithReply()
    state.composerText = "> q\n\n"
    state.requestComposerFocus(for: .quote)
    #expect(state.composerFocusToken == 1)
    state.present(.approval(ApprovalRequest(command: "ls")))
    #expect(state.composerFocusRequest == nil)
    #expect(state.composerFocusToken == nil)
  }

  /// The view's handled report clears the quote request like a new-chat one.
  @Test func handledReportClearsTheQuoteRequest() async {
    let store = TestStore(initialState: chatWithReply()) { ChatFeature() }

    await store.send(.quoteText("x")) {
      $0.composerText = "> x\n\n"
      $0.composerFocusRequestSerial = 1
      $0.composerFocusRequest = 1
      $0.composerFocusReason = .quote
    }
    await store.send(.composerFocusRequestHandled(token: 1)) {
      $0.composerFocusRequest = nil
    }
  }
}
