import Foundation
import UIKit
import XCTest

/// The one walk the measured layout tests use to find SwiftUI controls in a `UIWindow`-hosted
/// view. SwiftUI draws its controls — there is no `UIButton` to find — and publishes them only
/// as accessibility elements, so the accessibility tree is the one place a test can read a
/// control's label, frame and enabled state, and drive it (`accessibilityActivate()`).
///
/// **SwiftUI builds that tree only while accessibility is on.** Up to Xcode 26 the XCTest host
/// ran with it on; from Xcode 27.2 it does not, and every hosted walk came back empty. So the
/// first walk switches accessibility automation on for the test process (what XCUITest, KIF and
/// the accessibility-snapshot tools do), and every walk goes through here.
///
/// Not `@MainActor`-annotated so the existing nonisolated test helpers can call it unchanged;
/// every caller runs on the main thread (XCTest runs synchronous tests there).
enum AccessibilityTree {
  /// Every labelled element under `root`, depth first. A node's children are its accessibility
  /// elements (`accessibilityElementCount` / `accessibilityElement(at:)`, which also covers an
  /// `accessibilityElements` array) and, for a view, its subviews — SwiftUI may vend a control
  /// from either side.
  static func objects(in root: NSObject) -> [NSObject] {
    activate()
    var found: [NSObject] = []
    var seen = Set<ObjectIdentifier>()
    collect(root, into: &found, seen: &seen)
    return found
  }

  /// The first labelled element whose label is exactly `label`.
  static func element(labeled label: String, in root: NSObject) -> NSObject? {
    objects(in: root).first { $0.accessibilityLabel == label }
  }

  private static func collect(
    _ node: NSObject, into found: inout [NSObject], seen: inout Set<ObjectIdentifier>
  ) {
    guard seen.insert(ObjectIdentifier(node)).inserted else { return }
    if let label = node.accessibilityLabel, !label.isEmpty { found.append(node) }
    var children: [NSObject] = []
    let count = node.accessibilityElementCount()
    if count != NSNotFound, count > 0 {
      for index in 0..<count {
        if let child = node.accessibilityElement(at: index) as? NSObject { children.append(child) }
      }
    }
    if let view = node as? UIView { children += view.subviews }
    for child in children { collect(child, into: &found, seen: &seen) }
  }

  nonisolated(unsafe) private static var isActivated = false

  /// Switch accessibility automation on for this process, once, and give SwiftUI a run-loop
  /// turn to notice. `_AXSSetAutomationEnabled` lives in libAccessibility; in the simulator the
  /// library sits under the runtime root, so the path is resolved against it.
  static func activate() {
    guard !isActivated else { return }
    isActivated = true
    let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? ""
    guard
      let handle = dlopen(root + "/usr/lib/libAccessibility.dylib", RTLD_NOW)
        ?? dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
      let symbol = dlsym(handle, "_AXSSetAutomationEnabled")
    else {
      XCTFail("libAccessibility / _AXSSetAutomationEnabled not found")
      return
    }
    typealias SetEnabled = @convention(c) (Int32) -> Void
    unsafeBitCast(symbol, to: SetEnabled.self)(1)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
  }
}
