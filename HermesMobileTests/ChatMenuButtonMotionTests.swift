import ComposableArchitecture
import HermesKit
import SwiftUI
import UIKit
import XCTest

@testable import HermesMobile

/// #131: coming back to a chat whose turn is still running must leave the `…` toolbar button
/// at rest once the push has settled.
///
/// The running turn's header started its endless shimmer with `withAnimation` in `onAppear`.
/// On re-entry that ran while the toolbar was being built, so the button inherited the
/// repeating animation and slid ~2pt in a 1.4s loop until the chat was left. Measured on the
/// rendered (presentation) frame through the real `AppView` and reducers: the leak needs the
/// split view's push, a transcript longer than the screen and a tool call in the running turn —
/// without any one of them the button stays still even with the bug, so keep all three.
@MainActor
final class ChatMenuButtonMotionTests: XCTestCase {
  private var window: UIWindow?

  override func tearDown() async throws {
    window?.isHidden = true
    window?.rootViewController = nil
    window = nil
  }

  func testMenuButtonRestsAfterReturningToARunningChat() async throws {
    let gateway = Gateway()
    let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t")
    let sessions = [Session(id: "s1", title: "Chat", updatedAt: Date(), messageCount: 4)]
    let store = Store(
      initialState: AppFeature.State(
        home: SessionListFeature.State(
          connection: connection, sessions: IdentifiedArray(uniqueElements: sessions)
        )
      )
    ) {
      AppFeature().ignoring(\.task)
    } withDependencies: {
      $0.continuousClock = ContinuousClock()
      $0.date = .init { Date() }
      $0.uuid = .init { UUID() }
      $0.preferences = .inMemory()
      $0.hermesGateway.connect = { _, _ in gateway.connect() }
      $0.hermesGateway.send = { method, _ in try await gateway.send(method) }
      $0.hermesREST.cronJobs = { _, _ in [] }
      $0.hermesREST.pushPluginStatus = { _ in .unknown }
      $0.hermesProfiles.list = { _ in [Profile(name: "default", isDefault: true)] }
      $0.hermesREST.sessions = { _, _, _, _, _ in sessions }
      $0.hermesProfiles.sessions = { _, _, _, _, _, _, _ in sessions }
    }
    let window = UIWindow(windowScene: try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    ))
    window.rootViewController = UIHostingController(rootView: AppView(store: store))
    window.makeKeyAndVisible()
    self.window = window
    try await Task.sleep(for: .milliseconds(700))

    store.send(.home(.sessionTapped("s1")))
    try await Task.sleep(for: .milliseconds(1_200))
    store.send(.liveChat(.binding(.set(\.composerText, "Think hard"))))
    store.send(.liveChat(.composerSubmitted))
    let ticker = Task {
      gateway.emit(.messageStart)
      gateway.emit(.reasoningDelta(text: "Let me look. "))
      gateway.emit(.toolStart(toolID: "t1", name: "bash", title: "ls", argsText: nil))
      var i = 0
      while !Task.isCancelled {
        i += 1
        gateway.emit(.spinnerFrame(text: "pondering \(i)"))
        if i % 2 == 0 { gateway.emit(.reasoningDelta(text: "word ")) }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
    defer { ticker.cancel() }
    try await Task.sleep(for: .milliseconds(1_500))
    XCTAssertEqual(store.liveChat?.isSending, true)

    for visit in 1...2 {
      navigationController()?.popViewController(animated: true)
      try await Task.sleep(for: .milliseconds(1_500))
      store.send(.home(.sessionTapped("s1")))
      try await Task.sleep(for: .milliseconds(1_800))
      var positions: [CGFloat] = []
      for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(25))
        positions.append(try XCTUnwrap(menuButtonMinX(in: window), "No menu button on screen"))
      }
      let travel = try XCTUnwrap(positions.max()) - XCTUnwrap(positions.min())
      XCTAssertLessThan(travel, 0.1, "Visit \(visit): the menu button is still moving")
    }
  }

  private func navigationController() -> UINavigationController? {
    func find(_ controller: UIViewController) -> [UINavigationController] {
      ((controller as? UINavigationController).map { [$0] } ?? []) + controller.children.flatMap(find)
    }
    return window?.rootViewController.map(find)?.first { $0.viewControllers.count > 1 }
  }

  private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }

  /// The trailing bar button's on-screen x, as rendered (the presentation layer).
  private func menuButtonMinX(in window: UIWindow) -> CGFloat? {
    guard let bar = descendants(window).first(where: { $0 is UINavigationBar }) else { return nil }
    return descendants(bar)
      .filter { $0 is UIControl }
      .map { view -> CGRect in
        let layer = view.layer.presentation() ?? view.layer
        return layer.convert(layer.bounds, to: window.layer.presentation() ?? window.layer)
      }
      .filter { $0.midX > window.bounds.width * 0.75 && $0.width > 1 }
      .map(\.minX)
      .max()
  }
}

/// Answers the RPCs the leave-and-return path needs and lets the test push events.
private final class Gateway: Sendable {
  private let stream = LockIsolated<AsyncStream<GatewayFrame>.Continuation?>(nil)
  private let isRunning = LockIsolated(false)

  func connect() -> AsyncStream<GatewayFrame> {
    AsyncStream { continuation in
      stream.setValue(continuation)
      continuation.yield(GatewayFrame(.ready))
    }
  }

  func emit(_ event: GatewayEvent) {
    stream.value?.yield(GatewayFrame(event, sessionID: "live"))
  }

  func send(_ method: String) async throws -> JSONValue {
    try? await Task.sleep(for: .milliseconds(80))
    switch method {
    case "session.resume":
      let history: [JSONValue] = (0..<30).flatMap { index in
        [
          message("user", "Question \(index)"),
          message("assistant", String(repeating: "Lorem ipsum dolor sit amet. ", count: 12)),
        ]
      }
      return .object([
        "session_id": .string("live"), "resumed": .string("s1"),
        "messages": .array(history + [message("user", "Think hard")]),
        "running": .bool(isRunning.value),
      ])
    case "prompt.submit":
      isRunning.setValue(true)
      return .object(["status": .string("streaming")])
    default:
      return .object([:])
    }
  }

  private func message(_ role: String, _ text: String) -> JSONValue {
    .object(["role": .string(role), "content": .string(text)])
  }
}
