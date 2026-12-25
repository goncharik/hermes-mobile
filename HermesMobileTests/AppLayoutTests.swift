import ComposableArchitecture
import HermesKit
import SwiftUI
import UIKit
import XCTest

@testable import HermesMobile

@MainActor
final class AppLayoutTests: XCTestCase {
  func testRegularWidthAndHeightUseTheExistingSplitLayout() {
    let host = LayoutHost()
    host.render(horizontal: .regular, vertical: .regular)
    XCTAssertEqual(host.store.layout, .regular)
  }

  func testNarrowOrUnresolvedSizeClassesUseTheStack() {
    let host = LayoutHost()
    for (horizontal, vertical): (UserInterfaceSizeClass?, UserInterfaceSizeClass?) in [
      (.compact, .regular), (.compact, .compact), (nil, .regular), (.regular, nil)
    ] {
      host.render(horizontal: horizontal, vertical: vertical)
      XCTAssertEqual(host.store.layout, .compact)
    }
  }

  func testHeightChangesUpdateTheLayoutWithoutAWidthChange() {
    let host = LayoutHost()
    host.render(horizontal: .regular, vertical: .regular)
    XCTAssertEqual(host.store.layout, .regular)

    // A landscape phone can keep regular width while its height becomes compact.
    host.render(horizontal: .regular, vertical: .compact)
    XCTAssertEqual(host.store.layout, .compact)

    host.render(horizontal: .regular, vertical: .regular)
    XCTAssertEqual(host.store.layout, .regular)
  }

  func testSplitChatRendersOnceInTheDetailColumn() throws {
    let store = withDependencies {
      $0.continuousClock = ContinuousClock()
    } operation: {
      DemoMode.makeStore()
    }
    let host = LayoutHost(store: store)
    host.render(horizontal: .regular, vertical: .regular)
    let transcript = try XCTUnwrap(host.descendants(of: TranscriptCollectionView.self).first)
    let composer = try XCTUnwrap(host.descendants(of: ComposerInputTextView.self).first)
    XCTAssertEqual(host.descendants(of: ComposerInputTextView.self).count, 1)
    XCTAssertEqual(host.descendants(of: TranscriptCollectionView.self).count, 1)
    XCTAssertGreaterThan(transcript.bounds.width, host.window.bounds.width / 2)
    XCTAssertGreaterThan(composer.convert(composer.bounds, to: host.window).minX, 280)
  }

  /// The list is beside the chat from the start, on an upright iPad and on a wide window alike.
  func testTheListIsShownWhenTheSplitOpens() throws {
    for size in [CGSize(width: 834, height: 1210), CGSize(width: 950, height: 670)] {
      for vertical in [UserInterfaceSizeClass.regular, .compact] {
        let host = LayoutHost(store: newChatStore(), size: size)
        host.render(horizontal: .regular, vertical: vertical)
        host.settle()
        XCTAssertTrue(try host.showsList(), "\(size), \(vertical)")
      }
    }
  }

  /// A not-found chat opens the list the user has hidden, each time, and leaves the open chat as
  /// it is (`showListRequests`).
  func testAChatNotFoundOpensTheHiddenList() throws {
    let store = newChatStore()
    let host = LayoutHost(store: store)
    host.render(horizontal: .regular, vertical: .regular)
    host.settle()
    let composer = try XCTUnwrap(host.descendants(of: ComposerInputTextView.self).first)
    type("a draft", into: composer)

    for count in 1...2 {
      try host.splitController().hide(.primary)
      host.settle()
      XCTAssertFalse(try host.showsList())

      store.send(.pushTapped(PushTap(sessionID: "gone", type: "complete")))
      host.settle()
      XCTAssertEqual(store.showListRequests, count)
      XCTAssertTrue(try host.showsList())
    }
    let after = host.descendants(of: ComposerInputTextView.self)
    XCTAssertEqual(after.count, 1)
    XCTAssertTrue(after.first === composer, "the composer view is not replaced")
    XCTAssertEqual(after.first?.text, "a draft")
  }

  /// Another profile picked in a new chat (#63) replaces the slot under the SAME screen: the
  /// composer view stays (so does its keyboard), shows the draft, and what is typed next reaches
  /// the new chat.
  func testSwitchingANewChatKeepsItsComposer() throws {
    for vertical in [UserInterfaceSizeClass.compact, .regular] {
      let store = newChatStore()
      let host = LayoutHost(store: store)
      host.render(horizontal: .regular, vertical: vertical)
      if vertical == .compact {
        store.send(.home(.delegate(.createSession(initialComposerText: nil))))
      }
      host.settle()
      let composer = try XCTUnwrap(host.descendants(of: ComposerInputTextView.self).first)
      type("a draft", into: composer)
      XCTAssertEqual(store.liveChat?.composerText, "a draft")
      XCTAssertEqual(store.liveChat?.profileName, "default")

      store.send(.liveChat(.newChatProfileTapped(name: "work")))
      host.settle()
      XCTAssertEqual(store.liveChat?.profileName, "work")
      XCTAssertEqual(store.liveChat?.composerText, "a draft")
      let after = host.descendants(of: ComposerInputTextView.self)
      XCTAssertEqual(after.count, 1)
      XCTAssertTrue(after.first === composer, "the composer view is not replaced")
      XCTAssertEqual(after.first?.text, "a draft")

      try type("a longer draft", into: XCTUnwrap(after.first))
      XCTAssertEqual(store.liveChat?.composerText, "a longer draft")
    }
  }

  private func type(_ text: String, into composer: ComposerInputTextView) {
    composer.text = text
    composer.delegate?.textViewDidChange?(composer)
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  }

  /// A signed-in app with two profiles, no network and nothing stored.
  private func newChatStore() -> StoreOf<AppFeature> {
    let connection = ServerConnection(
      serverID: ServerID(rawValue: "server-1"),
      baseURL: URL(string: "http://hermes.test:9119")!, auth: .token("token")
    )
    let profiles = [Profile(name: "default", isDefault: true), Profile(name: "work")]
    return Store(
      initialState: AppFeature.State(
        home: SessionListFeature.State(
          connection: connection, profiles: IdentifiedArray(uniqueElements: profiles),
          profilesSupported: true
        )
      )
    ) {
      AppFeature().ignoring(\.task)
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.keychain = .inMemory()
      $0.chatSnapshot = .inMemory()
      $0.hermesProfiles.list = { _ in profiles }
      $0.hermesProfiles.sessions = { _, _, _, _, _, _, _ in [] }
      $0.hermesREST.session = { _, _, _ in nil }
      $0.hermesREST.cronJobs = { _, _ in [] }
      $0.hermesREST.pushPluginStatus = { _ in .unknown }
      $0.continuousClock = ContinuousClock()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.hermesGateway.connect = { _ in AsyncStream { _ in } }
      $0.hermesGateway.send = { _, _ in .object([:]) }
    }
  }
}

@MainActor
private final class LayoutHost {
  let store: StoreOf<AppFeature>
  private let controller = UIHostingController(rootView: AnyView(EmptyView()))
  let window: UIWindow

  init(store: StoreOf<AppFeature>? = nil, size: CGSize = CGSize(width: 950, height: 670)) {
    window = UIWindow(frame: CGRect(origin: .zero, size: size))
    self.store = store ?? Store(initialState: AppFeature.State()) {
      AppFeature().ignoring(\.task)
    }
    window.rootViewController = controller
    window.isHidden = false
  }

  func render(horizontal: UserInterfaceSizeClass?, vertical: UserInterfaceSizeClass?) {
    controller.rootView = AnyView(
      AppView(store: store)
        .environment(\.horizontalSizeClass, horizontal)
        .environment(\.verticalSizeClass, vertical)
        .dynamicTypeSize(.large)
    )
    controller.view.frame = window.bounds
    controller.view.setNeedsLayout()
    controller.view.layoutIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
  }

  /// Long enough for a push animation and a slot replacement.
  func settle() {
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    controller.view.layoutIfNeeded()
  }

  func splitController() throws -> UISplitViewController {
    func find(_ parent: UIViewController) -> UISplitViewController? {
      (parent as? UISplitViewController) ?? parent.children.lazy.compactMap(find).first
    }
    return try XCTUnwrap(find(controller))
  }

  func showsList() throws -> Bool {
    try splitController().displayMode != .secondaryOnly
  }

  func descendants<T: UIView>(of type: T.Type) -> [T] {
    func collect(_ view: UIView) -> [T] {
      ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(collect)
    }
    return collect(controller.view)
  }

  deinit {
    MainActor.assumeIsolated {
      window.isHidden = true
      window.rootViewController = nil
    }
  }
}
