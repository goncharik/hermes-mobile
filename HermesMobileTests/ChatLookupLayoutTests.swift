import ComposableArchitecture
import HermesKit
import SwiftUI
import UIKit
import XCTest

@testable import HermesMobile

/// Measured checks for "Looking for the chat…" / "Chat not found…" over a scrolled list (#63).
///
/// The message answers a tap on a push, a widget or a link, so it has to be on screen wherever the
/// reader left the list. As the first row it was above the visible rows of a scrolled list, and the
/// tap looked ignored. A snapshot renders a list at its top, where a row and a fixed message look
/// alike, so these tests host the real `SessionListView` in a window, scroll it and read the frames.
@MainActor
final class ChatLookupLayoutTests: XCTestCase {
  private static let phone = CGSize(width: 390, height: 844)
  /// The narrowest list column of the split view.
  private static let column = CGSize(width: 280, height: 834)

  private static let notFound = "Chat not found. It may have been deleted."
  private static let severalSilent =
    "Chat not found. Home Mac mini, Work laptop and Studio server didn’t answer, "
    + "so it may be on one of them."

  private var windows: [UIWindow] = []

  override func tearDown() async throws {
    for window in windows {
      window.isHidden = true
      window.rootViewController = nil
    }
    windows = []
    try await super.tearDown()
  }

  func testNotFoundIsOnScreenInAScrolledList() throws {
    try assertMessageIsOnScreen(.notFound(Self.notFound), in: host())
  }

  func testLookingIsOnScreenInAScrolledList() throws {
    try assertMessageIsOnScreen(.looking, in: host())
  }

  func testMessageIsOnScreenOnTheCronJobsTab() throws {
    try assertMessageIsOnScreen(.notFound(Self.notFound), in: host(tab: .cron))
  }

  func testMessageIsBelowTheOpenSearchField() throws {
    let list = host(isSearchPresented: true)
    try assertMessageIsOnScreen(.notFound(Self.notFound), in: list)
    let field = try XCTUnwrap(list.views(of: UITextField.self).first)
    let message = try XCTUnwrap(list.frame(of: Self.notFound))
    XCTAssertGreaterThanOrEqual(
      message.minY, list.frame(of: field).maxY, "The message is below the search field"
    )
  }

  /// A message that names several servers wraps in the narrow iPad column: several lines, all of
  /// them inside the column, beside a Dismiss button that is still there.
  func testLongMessageWrapsInTheNarrowestColumn() throws {
    let list = host(size: Self.column)
    try assertMessageIsOnScreen(.notFound(Self.severalSilent), in: list)
    let message = try XCTUnwrap(list.frame(of: Self.severalSilent))
    let dismiss = try XCTUnwrap(list.frame(of: "Dismiss"))
    XCTAssertGreaterThanOrEqual(message.minX, 0)
    XCTAssertLessThanOrEqual(message.maxX, dismiss.minX)
    XCTAssertLessThanOrEqual(dismiss.maxX, Self.column.width)
    let font = UIFont.preferredFont(
      forTextStyle: .footnote,
      compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
    )
    let needed = (Self.severalSilent as NSString).boundingRect(
      with: CGSize(width: message.width, height: .greatestFiniteMagnitude),
      options: .usesLineFragmentOrigin, attributes: [.font: font], context: nil
    )
    XCTAssertGreaterThan(needed.height, font.lineHeight * 2, "The text needs several lines")
    XCTAssertGreaterThanOrEqual(
      message.height, needed.height - 2, "Every line has its room: nothing is cut"
    )
  }

  /// A fixed message can't be scrolled like the row it was, so even the largest text has to leave
  /// room: the text and Dismiss are in the upper half of the list area. Only heights are checked: at
  /// this size the bottom bar is wider than the column, with or without a message.
  func testLongMessageLeavesRoomAtTheLargestTextSize() throws {
    let list = host(size: Self.column, typeSize: .accessibility5)
    list.show(.notFound(Self.severalSilent))
    let area = list.visibleArea
    for label in [Self.severalSilent, "Dismiss"] {
      let frame = try XCTUnwrap(list.frame(of: label))
      XCTAssertGreaterThanOrEqual(frame.minY, area.minY, label)
      XCTAssertLessThan(frame.maxY, area.midY, label)
    }
  }

  /// Dismiss works in the scrolled list, gives the space back and leaves the reader in place.
  func testDismissGivesTheSpaceBackAndKeepsThePosition() throws {
    let list = host()
    list.scroll(to: 1500)
    let before = try XCTUnwrap(list.rows().first)
    list.show(.notFound(Self.notFound))
    let button = try XCTUnwrap(AccessibilityTree.element(labeled: "Dismiss", in: list.root))
    XCTAssertTrue(list.visibleArea.contains(button.accessibilityFrame))
    XCTAssertTrue(button.accessibilityActivate())
    list.settle()
    XCTAssertNil(list.store.chatLookup)
    try assertBack(to: before, in: list)
  }

  /// The lookup can also end by itself: the chat was found, or another one was opened.
  func testEndOfTheLookupKeepsThePosition() throws {
    let list = host()
    list.scroll(to: 1500)
    let before = try XCTUnwrap(list.rows().first)
    list.show(.looking)
    list.show(nil)
    try assertBack(to: before, in: list)
  }

  /// At the top nothing is hidden either: the title moves down, below the message.
  func testMessageDoesNotCoverTheTopOfTheList() throws {
    let list = host()
    list.show(.notFound(Self.notFound))
    let message = try XCTUnwrap(list.frame(of: Self.notFound))
    let title = try XCTUnwrap(list.frame(of: "Sessions", trait: .header))
    XCTAssertTrue(list.visibleArea.contains(message))
    XCTAssertGreaterThanOrEqual(title.minY, message.maxY)
  }

  // MARK: - Assertions

  /// Scrolls down, shows `status` and checks that all of it is on screen, that a whole chat can be
  /// read below it and that the reader's place in the list is kept.
  private func assertMessageIsOnScreen(
    _ status: ChatLookupStatus, in list: HostedList,
    file: StaticString = #filePath, line: UInt = #line
  ) throws {
    list.scroll(to: 1500)
    let firstRow = try XCTUnwrap(list.rows().first, file: file, line: line)
    XCTAssertGreaterThan(firstRow.index, 5, "The list is scrolled down", file: file, line: line)
    list.show(status)

    let message = try XCTUnwrap(
      list.frame(of: status.text), "The message must be drawn", file: file, line: line
    )
    XCTAssertTrue(
      list.visibleArea.contains(message),
      "\(message) must be inside \(list.visibleArea)", file: file, line: line
    )
    // The rows move down with the message, by its height: the chat that was on top is not covered,
    // and the reader keeps their place.
    let moved = try XCTUnwrap(
      list.rows().first { $0.index == firstRow.index }, "The first chat is still on screen",
      file: file, line: line
    )
    XCTAssertGreaterThanOrEqual(moved.frame.minY, message.maxY, file: file, line: line)
    XCTAssertGreaterThan(moved.frame.minY, firstRow.frame.minY, file: file, line: line)
    XCTAssertLessThan(
      moved.frame.minY - firstRow.frame.minY, message.height + 60, file: file, line: line
    )
  }

  private func assertBack(
    to row: HostedList.Row, in list: HostedList,
    file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let now = try XCTUnwrap(list.rows().first, file: file, line: line)
    XCTAssertEqual(now.index, row.index, "The same chat is on top", file: file, line: line)
    XCTAssertEqual(
      now.frame.minY, row.frame.minY, accuracy: 1, "…at the same height", file: file, line: line
    )
  }

  // MARK: - Host

  private func host(
    size: CGSize = phone, tab: SessionListTab = .sessions, isSearchPresented: Bool = false,
    typeSize: DynamicTypeSize = .large
  ) -> HostedList {
    let list = HostedList(
      size: size, tab: tab, isSearchPresented: isSearchPresented, typeSize: typeSize
    )
    windows.append(list.window)
    return list
  }
}

/// The real list with 60 chats and 60 cron jobs, in a window of its own.
@MainActor
private final class HostedList {
  struct Row {
    var index: Int
    var frame: CGRect
  }

  let store: StoreOf<SessionListFeature>
  let window: UIWindow
  /// What the next `.pulledToRefresh` sets: `AppFeature` owns `chatLookup`, so the list has no
  /// action that shows one.
  private let nextLookup = LockIsolated<ChatLookupStatus?>(nil)

  var root: UIView { window.rootViewController!.view }

  init(size: CGSize, tab: SessionListTab, isSearchPresented: Bool, typeSize: DynamicTypeSize) {
    let now = Date(timeIntervalSince1970: 1_749_600_000)
    let sessions = (0..<60).map { index in
      Session(
        id: ChatID(serverID: .test, profileName: nil, sessionID: "s\(index)"),
        title: "Row \(index).", updatedAt: now.addingTimeInterval(-Double(index) * 60),
        startedAt: now, messageCount: 1
      )
    }
    let jobs = (0..<60).map { index in
      CronJob(
        id: CronJobID(serverID: .test, profileName: nil, jobID: "j\(index)"),
        name: "Row \(index).", state: "scheduled",
        nextRunAt: now.addingTimeInterval(Double(index + 1) * 3_600)
      )
    }
    store = Store(
      initialState: SessionListFeature.State(
        connection: ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "t"),
        sessions: IdentifiedArray(uniqueElements: sessions),
        now: now,
        selectedTab: tab,
        isSearchPresented: isSearchPresented,
        showsOnboardingTips: false,
        cronJobs: IdentifiedArray(uniqueElements: jobs)
      )
    ) { [nextLookup] in
      BindingReducer()
      // Only what is under test: the list's own loads would replace the rows.
      Reduce<SessionListFeature.State, SessionListFeature.Action> { state, action in
        switch action {
        case .pulledToRefresh:
          state.chatLookup = nextLookup.value
          return .none
        case .chatLookupDismissed:
          return SessionListFeature().reduce(into: &state, action: action)
        default:
          return .none
        }
      }
    }
    // In the app's scene: a list in a window without one keeps its first safe area, so the message
    // would not move the rows.
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
    window = UIWindow(windowScene: scene)
    window.frame = CGRect(origin: .zero, size: size)
    window.rootViewController = UIHostingController(
      rootView: NavigationStack { SessionListView(store: store) }.dynamicTypeSize(typeSize)
    )
    window.isHidden = false
    settle()
  }

  func settle() {
    for _ in 0..<3 {
      root.setNeedsLayout()
      root.layoutIfNeeded()
      RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }
  }

  func scroll(to offset: CGFloat) {
    scrollView.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
    settle()
  }

  func show(_ status: ChatLookupStatus?) {
    nextLookup.setValue(status)
    store.send(.pulledToRefresh)
    settle()
  }

  var scrollView: UICollectionView { views(of: UICollectionView.self).first! }

  /// Between the navigation bar, or the search field that replaces it, and the bottom bar.
  var visibleArea: CGRect {
    let bar = views(of: UINavigationBar.self).first { !$0.isHidden && $0.alpha > 0 }
    let field = views(of: UITextField.self).first
    let top = max(bar.map { frame(of: $0).maxY } ?? 0, field.map { frame(of: $0).maxY } ?? 0)
    let bottom = frame(of: "New session")?.minY ?? window.bounds.maxY
    return CGRect(x: 0, y: top, width: window.bounds.width, height: bottom - top)
  }

  /// The chats or cron jobs that are wholly in the visible area, top first.
  func rows() -> [Row] {
    let area = visibleArea
    return AccessibilityTree.objects(in: scrollView)
      .compactMap { object -> Row? in
        guard let label = object.accessibilityLabel, let name = label.range(of: "Row "),
          let index = Int(label[name.upperBound...].prefix(while: \.isNumber)),
          area.contains(object.accessibilityFrame)
        else { return nil }
        return Row(index: index, frame: object.accessibilityFrame)
      }
      .sorted { $0.frame.minY < $1.frame.minY }
  }

  func frame(of label: String, trait: UIAccessibilityTraits = []) -> CGRect? {
    AccessibilityTree.objects(in: root)
      .first { $0.accessibilityLabel == label && $0.accessibilityTraits.contains(trait) }?
      .accessibilityFrame
  }

  func frame(of view: UIView) -> CGRect { view.convert(view.bounds, to: nil) }

  func views<V: UIView>(of type: V.Type) -> [V] {
    func collect(_ view: UIView) -> [V] {
      (view as? V).map { [$0] } ?? view.subviews.flatMap(collect)
    }
    return collect(root)
  }
}
