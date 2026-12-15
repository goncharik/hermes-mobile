import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// r11#04: a new chat's first send submits the draft as it was when Send was tapped. The
/// composer stays editable while `session.create` is in flight; whatever is typed, attached or
/// cleared in that window must not change the first prompt — and must not be lost either: it
/// is what the composer holds once the first prompt has gone out.
@MainActor
struct FirstSendDraftSnapshotTests {
  private let conn = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")

  struct Call: Equatable, Sendable {
    let method: String
    let params: JSONValue
  }

  /// A store whose `session.create` waits until `release` is called, so the test can edit the
  /// composer while the create is in flight.
  private func makeStore(
    calls: LockIsolated<[Call]>, uploadFails: Bool = false
  ) -> (TestStoreOf<ChatFeature>, release: @Sendable () -> Void) {
    let (gate, gateContinuation) = AsyncStream<Void>.makeStream()
    let store = TestStore(
      initialState: ChatFeature.State(connection: conn, profileName: "work")
    ) { ChatFeature() } withDependencies: {
      $0.uuid = .incrementing
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.chatSnapshot = .inMemory()
      $0.hermesGateway.send = { @Sendable method, params in
        calls.withValue { $0.append(Call(method: method, params: params)) }
        switch method {
        case "session.create":
          for await _ in gate { break }
          return .object([
            "session_id": .string("live1"),
            "stored_session_id": .string("stored1"),
            "message_count": .number(0),
          ])
        case "image.attach_bytes" where uploadFails:
          throw GatewayError.server("upload refused")
        case "prompt.submit":
          return .object(["status": .string("streaming")])
        default:
          return .object([:])
        }
      }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)
    return (store, { gateContinuation.yield() })
  }

  private func settle(_ store: TestStoreOf<ChatFeature>) async {
    await store.finish()
    await store.skipReceivedActions(strict: false)
  }

  /// Connects the fresh chat, types `hello`, taps Send, and waits until the create is on the wire.
  private func tapSendOnFreshChat(
    _ store: TestStoreOf<ChatFeature>, calls: LockIsolated<[Call]>,
    attachments: [ComposerAttachment] = []
  ) async {
    await store.send(.gatewayEvent(.ready))
    await settle(store)
    await store.send(.binding(.set(\.composerText, "hello")))
    if !attachments.isEmpty { await store.send(.binding(.set(\.attachments, attachments))) }
    calls.setValue([])
    await store.send(.composerSubmitted)
    while !calls.value.contains(where: { $0.method == "session.create" }) {
      await Task.yield()
    }
  }

  private var submittedTexts: (LockIsolated<[Call]>) -> [String?] {
    { calls in calls.value.filter { $0.method == "prompt.submit" }.map { $0.params["text"]?.stringValue } }
  }

  @Test func textTypedDuringTheCreateIsNotSent() async {
    let calls = LockIsolated<[Call]>([])
    let (store, release) = makeStore(calls: calls)
    await tapSendOnFreshChat(store, calls: calls)

    await store.send(.binding(.set(\.composerText, "hello and more typed later")))
    release()
    await settle(store)

    #expect(submittedTexts(calls) == ["hello"])
    guard case let .message(role, text, _) = store.state.transcript.last?.kind else {
      Issue.record("no user row"); return
    }
    #expect(role == .user && text == "hello")
    // What was typed after the tap stays in the composer for the next message (the sent
    // "hello" is not repeated).
    #expect(store.state.composerText == "and more typed later")
  }

  @Test func draftClearedDuringTheCreateIsStillSent() async {
    let calls = LockIsolated<[Call]>([])
    let (store, release) = makeStore(calls: calls)
    await tapSendOnFreshChat(store, calls: calls)

    await store.send(.binding(.set(\.composerText, "")))
    release()
    await settle(store)

    #expect(submittedTexts(calls) == ["hello"])
    #expect(store.state.transcript.count == 1)
    #expect(store.state.isSending)
    #expect(store.state.composerText.isEmpty)
  }

  @Test func attachmentAddedDuringTheCreateIsNotUploaded() async {
    let calls = LockIsolated<[Call]>([])
    let (store, release) = makeStore(calls: calls)
    await tapSendOnFreshChat(store, calls: calls)

    let late = ComposerAttachment(
      id: UUID(), kind: .image, filename: "late.png", mimeType: "image/png", data: Data([1, 2])
    )
    await store.send(.binding(.set(\.attachments, [late])))
    release()
    await settle(store)

    #expect(!calls.value.map(\.method).contains("image.attach_bytes"))
    #expect(submittedTexts(calls) == ["hello"])
    // The late attachment stays staged for the next message.
    #expect(store.state.attachments == [late])
    #expect(store.state.composerText.isEmpty)
  }

  private func image(_ name: String) -> ComposerAttachment {
    ComposerAttachment(id: UUID(), kind: .image, filename: name, mimeType: "image/png", data: Data([1]))
  }

  /// An attachment draft: the composer holds the saved draft while it uploads; the late edits
  /// come back once the upload + submit land.
  @Test func lateEditsReturnAfterAnAttachmentSubmit() async {
    let calls = LockIsolated<[Call]>([])
    let (store, release) = makeStore(calls: calls)
    let photo = image("p.png")
    await tapSendOnFreshChat(store, calls: calls, attachments: [photo])

    let late = image("late.png")
    await store.send(.binding(.set(\.composerText, "next question")))
    await store.send(.binding(.set(\.attachments, [late])))
    release()
    await settle(store)

    #expect(calls.value.filter { $0.method == "image.attach_bytes" }.map { $0.params["filename"]?.stringValue } == ["p.png"])
    #expect(submittedTexts(calls) == ["hello"])
    #expect(store.state.composerText == "next question")
    #expect(store.state.attachments == [late])
  }

  /// A failed upload keeps the saved draft for the retry AND the late edits: nothing is lost.
  @Test func failedAttachmentSubmitKeepsDraftAndLateEdits() async {
    let calls = LockIsolated<[Call]>([])
    let (store, release) = makeStore(calls: calls, uploadFails: true)
    let photo = image("p.png")
    await tapSendOnFreshChat(store, calls: calls, attachments: [photo])

    let late = image("late.png")
    await store.send(.binding(.set(\.composerText, "next question")))
    await store.send(.binding(.set(\.attachments, [photo, late])))
    release()
    await settle(store)

    #expect(submittedTexts(calls).isEmpty)
    #expect(store.state.errorBanner == "Attachment failed: upload refused")
    #expect(store.state.composerText == "hello\n\nnext question")
    #expect(store.state.attachments.map(\.id) == [photo.id, late.id])
  }
}
