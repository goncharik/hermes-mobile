import SwiftUI
import UIKit
import XCTest

@testable import HermesMobile

/// The "Quote" item in agent prose's selection edit menu (`SelectableText.Coordinator`):
/// a non-empty selection gets the system's suggested actions plus Quote, which hands
/// `onQuote` exactly the selected substring; an empty range or no `onQuote` adds nothing.
@MainActor
final class SelectableTextQuoteMenuTests: XCTestCase {
  private let text = "First sentence here. Second sentence follows."

  private func hostedTextView() -> (UITextView, UIWindow) {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
    let view = UITextView(frame: window.bounds)
    view.isEditable = false
    view.isSelectable = true
    view.text = text
    window.addSubview(view)
    window.makeKeyAndVisible()
    return (view, window)
  }

  private let suggested: [UIMenuElement] = [
    UIAction(title: "Copy") { _ in },
    UIAction(title: "Look Up") { _ in },
  ]

  func testANonEmptySelectionAddsQuoteAfterTheSuggestedActions() throws {
    let (view, window) = hostedTextView()
    defer { window.isHidden = true }
    let coordinator = SelectableText.Coordinator()
    var quoted: [String] = []
    coordinator.onQuote = { quoted.append($0) }

    let range = (text as NSString).range(of: "Second sentence")
    let menu = try XCTUnwrap(
      coordinator.textView(view, editMenuForTextIn: range, suggestedActions: suggested)
    )

    XCTAssertEqual(menu.children.count, 3)
    XCTAssertEqual(menu.children.prefix(2).compactMap { ($0 as? UIAction)?.title }, ["Copy", "Look Up"])
    let quote = try XCTUnwrap(menu.children.last as? UIAction)
    XCTAssertEqual(quote.title, "Quote")
    XCTAssertEqual(quote.image, UIImage(systemName: "text.quote"))

    quote.performWithSender(nil, target: nil)
    XCTAssertEqual(quoted, ["Second sentence"])
  }

  func testAnEmptyRangeAddsNoQuote() throws {
    let (view, window) = hostedTextView()
    defer { window.isHidden = true }
    let coordinator = SelectableText.Coordinator()
    var quoted: [String] = []
    coordinator.onQuote = { quoted.append($0) }

    let menu = try XCTUnwrap(
      coordinator.textView(
        view, editMenuForTextIn: NSRange(location: 5, length: 0), suggestedActions: suggested
      )
    )
    XCTAssertEqual(menu.children.compactMap { ($0 as? UIAction)?.title }, ["Copy", "Look Up"])
    XCTAssertTrue(quoted.isEmpty)
  }

  func testNoQuoteHandlerAddsNoQuote() throws {
    let (view, window) = hostedTextView()
    defer { window.isHidden = true }
    let coordinator = SelectableText.Coordinator()

    let menu = try XCTUnwrap(
      coordinator.textView(
        view, editMenuForTextIn: NSRange(location: 0, length: 5), suggestedActions: suggested
      )
    )
    XCTAssertEqual(menu.children.compactMap { ($0 as? UIAction)?.title }, ["Copy", "Look Up"])
  }

  /// The representable wires its `onQuote` into the coordinator the delegate callback reads.
  func testTheRepresentableWiresOnQuoteIntoItsTextView() throws {
    var quoted: [String] = []
    let host = UIHostingController(
      rootView: SelectableText(
        attributed: NSAttributedString(string: text), onQuote: { quoted.append($0) }
      )
      .frame(width: 360)
    )
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    host.view.layoutIfNeeded()

    let textView = try XCTUnwrap(Self.firstTextView(in: host.view))
    let delegate = try XCTUnwrap(textView.delegate as? SelectableText.Coordinator)
    let range = (text as NSString).range(of: "First sentence")
    let menu = try XCTUnwrap(
      delegate.textView(textView, editMenuForTextIn: range, suggestedActions: [])
    )
    let quote = try XCTUnwrap(menu.children.last as? UIAction)
    quote.performWithSender(nil, target: nil)
    XCTAssertEqual(quoted, ["First sentence"])
  }

  private static func firstTextView(in view: UIView) -> UITextView? {
    if let textView = view as? UITextView { return textView }
    for subview in view.subviews {
      if let found = firstTextView(in: subview) { return found }
    }
    return nil
  }
}
