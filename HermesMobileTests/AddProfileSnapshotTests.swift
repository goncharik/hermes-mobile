import ComposableArchitecture
import HermesKit
import SnapshotTesting
import SwiftUI
import XCTest

@testable import HermesMobile

final class AddProfileSnapshotTests: SnapshotTestCase {
  private func view(_ state: AddProfileFeature.State) -> some View {
    NavigationStack {
      AddProfileView(
        store: Store(initialState: state) {
          AddProfileFeature()
        }
      )
    }
  }

  /// Pristine form: empty name (no inline error), clone-from-default on, empty SOUL.md,
  /// no banner. Create is disabled.
  func testAddProfile_pristine() {
    assertSnapshot(
      of: view(AddProfileFeature.State(connection: connection)),
      as: deviceImage()
    )
  }

  /// Inline-invalid name: `testOS` (uppercase) fails the profile-name regex, so the field
  /// renders in the destructive state with `ProfileName.hint` and Create stays disabled.
  func testAddProfile_inlineInvalidName() {
    assertSnapshot(
      of: view(AddProfileFeature.State(connection: connection, name: "testOS")),
      as: deviceImage()
    )
  }

  /// Server-400 banner: a reserved-name rejection from the agent surfaces the server
  /// `detail` verbatim in the warning banner below the form.
  func testAddProfile_serverErrorBanner() {
    assertSnapshot(
      of: view(
        AddProfileFeature.State(
          connection: connection,
          name: "work",
          errorBanner: "Profile name 'work' is reserved."
        )
      ),
      as: deviceImage()
    )
  }

  // MARK: The Server row (#63)

  private func twoServersState() -> AddProfileFeature.State {
    let work = ServerConnection(
      serverID: .other, baseURL: URL(string: "http://work.tailnet:9119")!, auth: .token("t")
    )
    return AddProfileFeature.State(
      connection: work,
      servers: [
        AddProfileFeature.ServerOption(name: "Home", connection: connection),
        AddProfileFeature.ServerOption(name: "Work", connection: work),
      ],
      showsServerRow: true
    )
  }

  /// One server: no Server row.
  func testAddProfile_oneServer_dark() {
    assertSnapshot(
      of: view(AddProfileFeature.State(connection: connection, name: "research")), as: deviceImage()
    )
  }

  func testAddProfile_oneServer_light() {
    assertSnapshot(
      of: view(AddProfileFeature.State(connection: connection, name: "research")),
      as: deviceImage(appearance: .light)
    )
  }

  /// Two servers: the Server row leads the form, here on "Work".
  func testAddProfile_twoServers_dark() {
    assertSnapshot(of: view(twoServersState()), as: deviceImage())
  }

  func testAddProfile_twoServers_light() {
    assertSnapshot(of: view(twoServersState()), as: deviceImage(appearance: .light))
  }
}
