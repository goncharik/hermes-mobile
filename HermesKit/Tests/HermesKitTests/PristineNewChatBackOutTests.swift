import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// #213: backing out of a never-prompted new chat adds no row and no glow — the app never
/// inserts the row itself (the server list hides it via `min_messages=1`).
@MainActor
struct PristineNewChatBackOutTests {
  private let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok")

  /// Even after an early `session.create` handshake (a chip-tap create, r11 — a plain open
  /// creates none) the pop only tears the idle slot down (`persistNow` → `teardown` →
  /// `clearLiveChat`). From the pop on the store is EXHAUSTIVE:
  /// a received `.home(.setSessionRunning)` (or any other unasserted action or state change)
  /// fails the test, and `home` is never mutated.
  @Test func backingOutOfPristineNewChatAddsNoRowOrGlow() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = TestClock()
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.notFound }
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
      $0.hermesGateway.send = { @Sendable _, _ in .object([:]) }
    }

    // Setup (open + handshake) is not under test.
    store.exhaustivity = .off(showSkippedAssertions: false)
    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    await store.send(.liveChat(.task))
    await store.send(.liveChat(.sessionResult(.success(
      SessionHandle(sessionID: "live-new", storedSessionID: "20260610_new")
    ))))
    #expect(store.state.liveChat?.storedSessionID == "20260610_new")
    #expect(store.state.home?.sessions.isEmpty == true)
    await store.receive(\.newChatProfilesLoaded)
    await store.skipReceivedActions(strict: false)

    // From the pop on: exhaustive.
    store.exhaustivity = .on
    await store.send(.path(.popFrom(id: store.state.path.ids.last!))) {
      $0.path = StackState()
    }
    await store.send(.chatViewDisappeared)
    await store.receive(\.liveChat.viewDisappeared) {
      $0.liveChat?.isOnScreen = false
    }
    await store.receive(\.liveChat.persistNow)
    await store.receive(\.liveChat.teardown) {
      $0.liveChat?.composerFocusRequest = nil
    }
    await store.receive(\.clearLiveChat) {
      $0.liveChat = nil
    }
    #expect(store.state.home?.sessions.isEmpty == true)
  }
}
