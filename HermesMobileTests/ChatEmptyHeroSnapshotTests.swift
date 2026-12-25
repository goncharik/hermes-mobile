import ComposableArchitecture
import HermesKit
import SnapshotTesting
import SwiftUI
import XCTest

@testable import HermesMobile

/// Snapshots for the empty-chat hero (#80) that replaces the transcript region while
/// `ChatFeature.State.showsEmptyHero` is true: the wordmark over the new chat's question (#63) or,
/// in an existing chat, over the tagline.
///
/// Every component render pins BOTH width and height: the hero fills the greedy slot the
/// transcript (a scrollable region) would occupy, and `componentImage()` renders at
/// `.sizeThatFits`, which offers a greedy view nothing along either axis — an unpinned hero
/// would record its text's natural size, not the centered region it actually paints.
/// `.dynamicTypeSize(.large)` is pinned so the render doesn't follow the simulator's text
/// size; the accessibility variant varies it deliberately.
final class ChatEmptyHeroSnapshotTests: SnapshotTestCase {
  /// The 760pt column the readable-width cap gives the hero on iPad regular width
  /// (`ChatLayout.readableMaxWidth`) — read from HermesKit so the two never drift.
  private let columnWidth = ChatLayout.readableMaxWidth
  /// Tall enough that the hero's vertical centering is visible, short enough to read.
  private let regionHeight: CGFloat = 480
  /// The simulator's own width (the column below the cap), with the iPhone 17 Pro's as the
  /// fallback when the runtime doesn't report one.
  private var phoneWidth: CGFloat { device.size?.width ?? 390 }

  private func host(
    _ prompt: NewChatPrompt? = nil, width: CGFloat? = nil, dynamicType: DynamicTypeSize = .large
  ) -> some View {
    ChatEmptyHeroView(prompt: prompt)
      .frame(width: width ?? phoneWidth, height: regionHeight)
      .background(Color(uiColor: .systemBackground))
      .dynamicTypeSize(dynamicType)
  }

  // MARK: A new chat (#63)

  private static let profiles = [Profile(name: "default", isDefault: true), Profile(name: "work")]
  private static let servers = [
    Server(id: ServerID(rawValue: "server-1"), name: "Studio Mac", address: "http://studio:9119"),
    Server(id: ServerID(rawValue: "server-2"), address: "http://home.example:9119"),
  ]

  private let oneServer = NewChatPrompt(profileName: "default", profiles: profiles)
  private let twoServers = NewChatPrompt(
    profileName: "default", profiles: profiles, server: servers[0], servers: servers
  )
  private let noProfiles = NewChatPrompt(profileName: nil)

  /// One server: the question with the profile, no server line.
  func testNewChat_oneServer_dark() {
    assertSnapshot(of: host(oneServer), as: componentImage())
  }

  func testNewChat_oneServer_light() {
    assertSnapshot(of: host(oneServer), as: componentImage(appearance: .light))
  }

  /// Several servers: the server line under the question.
  func testNewChat_twoServers_dark() {
    assertSnapshot(of: host(twoServers), as: componentImage())
  }

  func testNewChat_twoServers_light() {
    assertSnapshot(of: host(twoServers), as: componentImage(appearance: .light))
  }

  /// A server without profiles: the question alone.
  func testNewChat_noProfiles_dark() {
    assertSnapshot(of: host(noProfiles), as: componentImage())
  }

  func testNewChat_noProfiles_light() {
    assertSnapshot(of: host(noProfiles), as: componentImage(appearance: .light))
  }

  /// Everything wraps and nothing is cut off at a large accessibility size.
  func testNewChat_twoServers_accessibility3() {
    assertSnapshot(of: host(twoServers, dynamicType: .accessibility3), as: componentImage())
  }

  // MARK: An existing chat without messages

  func testExistingEmptyChat_tagline_dark() {
    assertSnapshot(of: host(), as: componentImage())
  }

  func testExistingEmptyChat_tagline_light() {
    assertSnapshot(of: host(), as: componentImage(appearance: .light))
  }

  // MARK: 760pt column (the readable-width cap on iPad)

  func testHero_readableColumn_dark() {
    assertSnapshot(of: host(width: columnWidth), as: componentImage())
  }

  func testHero_readableColumn_light() {
    assertSnapshot(of: host(width: columnWidth), as: componentImage(appearance: .light))
  }

  // MARK: Dynamic Type

  /// `.accessibility3` at phone width: the wordmark wraps onto a second line rather than
  /// truncating, and the tagline stays legible and centered under it.
  func testHero_phoneWidth_accessibility3() {
    assertSnapshot(
      of: host(width: phoneWidth, dynamicType: .accessibility3),
      as: componentImage()
    )
  }

  // MARK: Region swap in `ChatView`

  /// A brand-new chat (no stored id, empty transcript) renders the hero in the transcript's
  /// region with the composer pinned below — the swap `ChatView.transcript` performs on
  /// `showsEmptyHero`. The fixed `phoneWidth`×700 frame stands in for the device: `deviceImage()`
  /// hosts in the key window and would fire `.task` (a real connect attempt) — this stays a
  /// deterministic layer render. The state is seeded `.ready` so no banner shares the frame.
  func testChatView_newChat_showsHero() {
    let view = NavigationStack {
      ChatView(
        store: Store(initialState: ChatFeature.State(connection: connection, status: .ready)) {
          ChatFeature()
        } withDependencies: {
          $0.hermesGateway.connect = { _ in AsyncStream { _ in } }
          $0.continuousClock = ImmediateClock()
        }
      )
    }
    .frame(width: phoneWidth, height: 700)
    .dynamicTypeSize(.large)
    assertSnapshot(of: view, as: componentImage())
  }
}
