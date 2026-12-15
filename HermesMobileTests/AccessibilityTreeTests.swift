import SwiftUI
import UIKit
import XCTest

/// Guards the one helper every measured accessibility test reads through
/// (`AccessibilityTree`). Under Xcode 27.2 the XCTest host no longer turns accessibility on, so
/// SwiftUI never builds the element tree for a `UIWindow`-hosted view and every walk came back
/// empty — the measured suites failed with "must be in the accessibility tree". This pins the
/// helper's contract on a plain SwiftUI screen, independent of any feature view.
@MainActor
final class AccessibilityTreeTests: XCTestCase {
  private var window: UIWindow?

  override func tearDown() {
    window?.isHidden = true
    window = nil
    super.tearDown()
  }

  private func hostProbe() -> UIView {
    let view = VStack(spacing: 20) {
      Button("Probe Approve") {}
      Button("Probe Deny") {}.disabled(true)
    }
    let controller = UIHostingController(rootView: view)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    self.window = window
    controller.view.layoutIfNeeded()
    return controller.view
  }

  func testHostedSwiftUIButtonsAreInTheTree() throws {
    let root = hostProbe()
    let elements = AccessibilityTree.objects(in: root)
    let labels = elements.compactMap(\.accessibilityLabel)

    let approve = try XCTUnwrap(
      elements.first { $0.accessibilityLabel == "Probe Approve" },
      "a hosted SwiftUI Button must be in the accessibility tree — \(labels)"
    )
    let deny = try XCTUnwrap(
      elements.first { $0.accessibilityLabel == "Probe Deny" },
      "a disabled SwiftUI Button must be in the accessibility tree too — \(labels)"
    )

    XCTAssertFalse(approve.accessibilityTraits.contains(.notEnabled))
    XCTAssertTrue(deny.accessibilityTraits.contains(.notEnabled))

    // A real, laid-out frame inside the window, one control above the other.
    let approveFrame = approve.accessibilityFrame
    let denyFrame = deny.accessibilityFrame
    XCTAssertFalse(approveFrame.isEmpty)
    XCTAssertFalse(denyFrame.isEmpty)
    XCTAssertTrue(root.window!.bounds.contains(approveFrame), "\(approveFrame)")
    XCTAssertLessThan(approveFrame.maxY, denyFrame.minY)
  }
}
