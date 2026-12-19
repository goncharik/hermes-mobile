import HermesKit
import SwiftUI
import UIKit
import XCTest

@testable import HermesMobile

/// The build-77 report of #125: on a long chat with the keyboard up, the reader scrolls up one
/// screen (which dismisses the keyboard), and the list jumps to the bottom when the reply's first
/// words land.
///
/// The keyboard hiding grows the transcript at the bottom, which used up most of the scroll and
/// left the reader inside the 60pt pin threshold, so the renderer re-pinned them by geometry. The
/// pin now follows the user's scroll direction (`TranscriptScrollMath.pinnedAfterUserScroll`).
///
/// Measured, not snapshotted: the real `CollectionTranscriptView` in a `UIWindow`, the user scroll
/// driven through its own scroll delegate, the keyboard modelled as the transcript's frame growing
/// over the second half of the drag, and the rows delivered as the reducer's 50-row bottom window.
/// Red-checked against the geometric pin: the reader's row moved and the list landed on the bottom.
final class TranscriptKeyboardScrollTests: XCTestCase {
  private static let keyboardUpHeight: CGFloat = 350
  private static let keyboardDownHeight: CGFloat = 650

  private var window: UIWindow?

  override func tearDown() {
    window?.isHidden = true
    window?.rootViewController = nil
    window = nil
    super.tearDown()
  }

  /// Resuming a chat opens it at the latest message. When the keyboard changes the available
  /// height, moving the list inside layout can make the navigation bar resize it again. The
  /// correction must wait until layout finishes and respect a drag that starts in the meantime.
  @MainActor
  func testOpeningKeyboardInResumedChatWaitsForLayoutAndYieldsToADrag() throws {
    let rows = Self.window(Array(0..<120), [:])
    let (view, resize) = try hostTranscript(rows)
    let originalOffset = view.contentOffset.y
    let originalHeight = view.bounds.height
    XCTAssertGreaterThan(originalOffset, 300)

    resize(500)
    resize(Self.keyboardUpHeight)
    XCTAssertEqual(
      originalHeight - view.bounds.height, Self.keyboardDownHeight - Self.keyboardUpHeight,
      accuracy: 0.5
    )
    XCTAssertEqual(
      view.contentOffset.y, originalOffset, accuracy: 0.5,
      "The transcript must not scroll during keyboard layout"
    )
    waitForBottom(view, rowCount: rows.count)

    // A taller keyboard starts another resize just as the reader goes back through history.
    resize(Self.keyboardUpHeight - 50)
    let touchedOffset = view.contentOffset.y
    view.delegate?.scrollViewWillBeginDragging?(view)
    waitForQueuedScroll()
    XCTAssertEqual(view.contentOffset.y, touchedOffset, accuracy: 0.5)
    view.contentOffset.y -= 160
    view.delegate?.scrollViewDidScroll?(view)
    view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false)
    let parkedOffset = view.contentOffset.y
    waitForQueuedScroll()
    XCTAssertEqual(view.contentOffset.y, parkedOffset, accuracy: 0.5)
  }

  /// Rotation can briefly give the transcript a zero-height column. Once it has a usable
  /// frame again, a reader at the latest message should stay there. Asking UIKit to scroll
  /// to the same position on every layout pass can keep the transition from finishing.
  @MainActor
  func testRotationSkipsEmptyFramesAndStopsScrollingAtTheBottom() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 660))
    self.window = window
    let view = ScrollRecordingCollectionView(
      frame: window.bounds, collectionViewLayout: TranscriptLayout.makeLayout()
    )
    view.contentInsetAdjustmentBehavior = .never
    window.addSubview(view)
    window.isHidden = false
    let coordinator = CollectionTranscriptView<Text>.Coordinator(
      onLoadOlder: {}, cell: { _ in Text("Message") }
    )
    view.delegate = coordinator
    coordinator.configure(collectionView: view)
    let rows = Self.window(Array(0..<50), [:])
    coordinator.apply(items: rows.map(TranscriptItem.row), rowIDs: rows.map(\.id))
    waitForBottom(view, rowCount: rows.count)
    XCTAssertGreaterThan(view.contentOffset.y, 0)

    view.frame.size = CGSize(width: 320, height: 0)
    coordinator.didLayout(viewportShrank: true)
    // Let the queued adjustment run. A later pass at the same height also needs to wait.
    waitForQueuedScroll()
    XCTAssertGreaterThan(Self.distanceFromBottom(view), 0.5)
    let before = view.scrollCount
    coordinator.didLayout(viewportShrank: false)
    XCTAssertEqual(view.scrollCount, before, "There is no visible bottom during the transition")

    view.frame.size.height = 200
    view.layoutIfNeeded()
    view.contentOffset.y = view.contentSize.height - view.bounds.height - 20
    let restored = view.scrollCount
    coordinator.didLayout(viewportShrank: false)
    XCTAssertEqual(view.scrollCount, restored + 1)
    XCTAssertEqual(Self.distanceFromBottom(view), 0, accuracy: 0.5)
    coordinator.didLayout(viewportShrank: false)
    XCTAssertEqual(view.scrollCount, restored + 1, "A settled layout must not start another scroll")
  }

  /// If the transcript leaves its window during a resize, the first layout after
  /// it returns must still report the change in height.
  @MainActor
  func testRotationMeasuresTheShrinkWhenTheTranscriptRejoinsTheWindow() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
    self.window = window
    let view = TranscriptCollectionView(
      frame: window.bounds, collectionViewLayout: TranscriptLayout.makeLayout()
    )
    var shrinkHeights: [CGFloat] = []
    view.onLayout = { [weak view] shrank in
      if shrank, let view { shrinkHeights.append(view.bounds.height) }
    }
    window.addSubview(view)
    window.isHidden = false
    view.layoutIfNeeded()
    view.removeFromSuperview()
    view.frame.size.height = 350
    view.layoutIfNeeded()
    XCTAssertTrue(shrinkHeights.isEmpty)
    window.addSubview(view)
    view.layoutIfNeeded()
    XCTAssertEqual(shrinkHeights, [350])
  }

  /// A drag ends the initial scroll to the latest row. If the reader is still at the
  /// bottom, rotation must keep that message visible even after a zero-height frame.
  /// A reader who moved up to older messages should stay there instead.
  @MainActor
  func testRotationFollowsOnlyAReaderStillAtTheBottomAfterADrag() throws {
    let rows = Self.window(Array(0..<120), [:])
    let (view, resize) = try hostTranscript(rows)

    func rotate(to height: CGFloat) {
      resize(0)
      XCTAssertEqual(view.bounds.height, 0)
      waitForQueuedScroll()
      resize(height)
      XCTAssertGreaterThan(view.bounds.height, 0)
      waitForQueuedScroll()
    }

    view.delegate?.scrollViewWillBeginDragging?(view)
    view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false)
    rotate(to: 350)
    waitForBottom(view, rowCount: rows.count)

    view.delegate?.scrollViewWillBeginDragging?(view)
    view.contentOffset.y -= 160
    view.delegate?.scrollViewDidScroll?(view)
    view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false)
    rotate(to: 200)
    XCTAssertGreaterThan(Self.distanceFromBottom(view), 100)
  }

  /// One screen of scrolling ends 50pt from the bottom once the keyboard is gone; a scroll the
  /// keyboard fully uses up ends on the bottom. Neither reader may be moved by the reply.
  @MainActor
  func testReaderWhoScrolledUpWithTheKeyboardStaysPutWhenTheReplyStreams() throws {
    for scroll: CGFloat in [300, 350] {
      var transcript = Array(0..<120)
      var texts: [Int: String] = [:]
      let controller = UIHostingController(rootView: Harness(rows: Self.window(transcript, texts)))
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
      window.rootViewController = controller
      window.isHidden = false
      self.window = window
      controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: Self.keyboardUpHeight)
      controller.view.layoutIfNeeded()
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      let view = try XCTUnwrap(Self.collectionView(in: controller.view))
      func render() {
        controller.rootView = Harness(rows: Self.window(transcript, texts))
        controller.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        view.layoutIfNeeded()
      }

      // Send: the user's row and the thinking row land while pinned (each slides the window).
      transcript.append(1000); texts[1000] = "hello"; render()
      transcript.append(1001); texts[1001] = "Thinking…"; render()
      XCTAssertLessThan(Self.distanceFromBottom(view), 1, "scroll \(scroll): pinned after the send")

      // Scroll up; the keyboard hides over the second half of the drag.
      view.delegate?.scrollViewWillBeginDragging?(view)
      for step in 1...10 {
        view.contentOffset.y -= scroll / 10
        if step > 5 {
          let progress = CGFloat(step - 5) / 5
          let height = Self.keyboardUpHeight + (Self.keyboardDownHeight - Self.keyboardUpHeight) * progress
          controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: height)
          controller.view.layoutIfNeeded()
        }
        view.delegate?.scrollViewDidScroll?(view)
      }
      view.delegate?.scrollViewDidEndDragging?(view, willDecelerate: false)
      RunLoop.current.run(until: Date().addingTimeInterval(0.1))
      view.layoutIfNeeded()
      let before = try XCTUnwrap(Self.topRow(in: view, transcript: transcript))

      // The reply's first words land above the thinking row, then keep streaming.
      transcript.insert(1002, at: transcript.count - 1)
      texts[1002] = "The"
      render()
      for word in ["reply", "keeps", "streaming", "in", "more", "words"] {
        texts[1002]! += " " + word
        render()
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.6))
      view.layoutIfNeeded()

      let after = try XCTUnwrap(Self.topRow(in: view, transcript: transcript))
      XCTAssertEqual(after.id, before.id, "scroll \(scroll): the reader's top row must stay on top")
      XCTAssertEqual(after.y, before.y, accuracy: 0.5, "scroll \(scroll): and at the same on-screen y")
      XCTAssertGreaterThan(Self.distanceFromBottom(view), 1, "scroll \(scroll): not jumped to the bottom")
      window.isHidden = true
    }
  }

  // MARK: - Fixtures and geometry

  @MainActor
  private func hostTranscript(_ rows: [ChatRow]) throws -> (UICollectionView, (CGFloat) -> Void) {
    let controller = UIHostingController(rootView: Harness(rows: rows))
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: Self.keyboardDownHeight))
    window.rootViewController = controller
    window.isHidden = false
    self.window = window
    controller.view.layoutIfNeeded()
    let view = try XCTUnwrap(Self.collectionView(in: controller.view))
    waitForBottom(view, rowCount: rows.count)
    return (view, { height in
      controller.view.frame.size.height = height
      controller.view.layoutIfNeeded()
      view.layoutIfNeeded()
    })
  }

  /// The first layout uses estimated heights. Wait for the real rows and the queued scroll
  /// before measuring the next resize, including on a busy simulator.
  @MainActor
  private func waitForBottom(
    _ view: UICollectionView, rowCount: Int, file: StaticString = #filePath, line: UInt = #line
  ) {
    let deadline = Date().addingTimeInterval(2)
    repeat {
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
      view.layoutIfNeeded()
    } while (view.numberOfItems(inSection: 0) != rowCount || abs(Self.distanceFromBottom(view)) > 0.5)
      && Date() < deadline
    XCTAssertEqual(view.numberOfItems(inSection: 0), rowCount, file: file, line: line)
    XCTAssertEqual(Self.distanceFromBottom(view), 0, accuracy: 0.5, file: file, line: line)
  }

  /// Wait for work that was already queued when the keyboard moved. A cancelled scroll
  /// must leave the position unchanged even after its turn on the main queue.
  @MainActor
  private func waitForQueuedScroll() {
    let finished = expectation(description: "Queued scroll had a chance to run")
    DispatchQueue.main.async { finished.fulfill() }
    wait(for: [finished], timeout: 2)
  }

  /// The reducer's 50-row bottom window over `transcript`.
  private static func window(_ transcript: [Int], _ texts: [Int: String]) -> [ChatRow] {
    transcript.suffix(50).map { number in
      ChatRow(id: rowID(number), kind: .message(
        role: number.isMultiple(of: 2) ? .assistant : .user,
        text: texts[number] ?? "Message \(number). An older message with enough text to wrap over a few lines.",
        isComplete: true
      ))
    }
  }

  private static func rowID(_ number: Int) -> ChatRow.ID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
  }

  /// The topmost row on screen and its top edge in viewport coordinates.
  private static func topRow(in view: UICollectionView, transcript: [Int]) -> (id: Int, y: CGFloat)? {
    let visibleWindow = Array(transcript.suffix(50))
    return view.indexPathsForVisibleItems
      .compactMap { indexPath -> (id: Int, y: CGFloat)? in
        guard let frame = view.layoutAttributesForItem(at: indexPath)?.frame,
              frame.maxY > view.contentOffset.y, indexPath.item < visibleWindow.count
        else { return nil }
        return (visibleWindow[indexPath.item], frame.minY - view.contentOffset.y)
      }
      .min { $0.y < $1.y }
  }

  private static func distanceFromBottom(_ view: UICollectionView) -> CGFloat {
    TranscriptScrollMath.maxOffsetY(
      contentHeight: view.contentSize.height, viewportHeight: view.bounds.height,
      topInset: view.adjustedContentInset.top, bottomInset: view.adjustedContentInset.bottom
    ) - view.contentOffset.y
  }

  private static func collectionView(in view: UIView) -> UICollectionView? {
    if let found = view as? UICollectionView { return found }
    for sub in view.subviews {
      if let found = collectionView(in: sub) { return found }
    }
    return nil
  }
}

/// Counts scroll requests even when UIKit rounds the destination to the current pixel.
private final class ScrollRecordingCollectionView: UICollectionView {
  private(set) var scrollCount = 0

  override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
    scrollCount += 1
    super.setContentOffset(contentOffset, animated: animated)
  }
}

/// The transcript as `ChatView` mounts it, with plain text cells.
private struct Harness: View {
  let rows: [ChatRow]

  var body: some View {
    CollectionTranscriptView(
      items: rows.map(TranscriptItem.row), rowIDs: rows.map(\.id),
      turnState: .streaming, canLoadOlder: true, onLoadOlder: {}
    ) { item in
      Text(Self.text(item)).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
    }
    .dynamicTypeSize(.large)
  }

  private static func text(_ item: TranscriptItem) -> String {
    if case let .row(row) = item, case let .message(_, text, _) = row.kind { return text }
    return ""
  }
}
