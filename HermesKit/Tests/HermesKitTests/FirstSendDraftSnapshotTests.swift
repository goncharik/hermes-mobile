import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// r11#04: a new chat's first send submits the draft as it was when Send was tapped. The
/// composer stays editable while `session.create` is in flight; whatever is typed, attached or
/// cleared in that window must not change the first prompt.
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
    calls: LockIsolated<[Call]>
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
    _ store: TestStoreOf<ChatFeature>, calls: LockIsolated<[Call]>
  ) async {
    await store.send(.gatewayEvent(.ready))
    await settle(store)
    await store.send(.binding(.set(\.composerText, "hello")))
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
  }
}
