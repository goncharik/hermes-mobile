import ComposableArchitecture
import HermesKit
import SwiftUI

/// The two filter pills above the sessions (#63): "All servers" and "All profiles". Each opens a
/// menu and picks one value; the first menu item clears it. What the menus hold and when a pill
/// shows is decided in `SessionListFeature.State`.
struct SessionFilterPills: View {
  let store: StoreOf<SessionListFeature>

  var body: some View {
    HStack(spacing: 8) {
      if store.showsServerPill {
        pill(store.serverPillTitle, isChosen: store.filter.serverID != nil) {
          serverMenu
        }
        .accessibilityLabel("Server: \(store.serverPillTitle)")
      }
      if store.showsProfilePill {
        pill(store.profilePillTitle, isChosen: store.filter.profileName != nil) {
          profileMenu
        }
        .accessibilityLabel("Profile: \(store.profilePillTitle)")
      }
    }
  }

  @ViewBuilder
  private var serverMenu: some View {
    choice("All servers", isOn: store.filter.serverID == nil) { store.send(.serverPicked(nil)) }
    Section {
      ForEach(store.servers) { server in
        choice(server.server.shortName, isOn: store.filter.serverID == server.id) {
          store.send(.serverPicked(server.id))
        }
      }
    }
  }

  private var profileMenu: some View {
    ForEach(store.profileMenu.sections) { section in
      Section {
        ForEach(section.items, id: \.self) { item in
          profileMenuItem(item)
        }
      } header: {
        if let title = section.title { Text(title) }
      }
    }
  }

  @ViewBuilder
  private func profileMenuItem(_ item: ProfileFilterMenu.Item) -> some View {
    switch item {
    case .allProfiles:
      choice("All profiles", isOn: store.filter.profileName == nil) {
        store.send(.profilePicked(nil))
      }
    case let .profile(scope):
      choice(
        scope.profileName,
        isOn: store.filter == SessionFilter(serverID: scope.serverID, profileName: scope.profileName)
      ) {
        store.send(.profilePicked(scope))
      }
    case .addProfile:
      Button("Add profile", systemImage: "plus") { store.send(.addProfileTapped) }
    }
  }

  /// A menu item that picks a value; a `Toggle` draws the menu's own checkmark.
  private func choice(_ title: String, isOn: Bool, pick: @escaping () -> Void) -> some View {
    Toggle(title, isOn: Binding(get: { isOn }, set: { _ in pick() }))
  }

  /// A glass capsule with the choice and a chevron: muted while nothing is chosen.
  private func pill(
    _ title: String, isChosen: Bool, @ViewBuilder menu: () -> some View
  ) -> some View {
    Menu(content: menu) {
      HStack(spacing: 6) {
        Text(title)
          .lineLimit(1)
        Image(systemName: "chevron.down")
          .font(.caption.weight(.semibold))
      }
      .font(.subheadline.weight(isChosen ? .semibold : .regular))
      .foregroundStyle(isChosen ? .primary : .secondary)
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .contentShape(Capsule())
      .modifier(GlassBackground(shape: Capsule(), isInteractive: true))
    }
    // Two menus in one list row: with the default style a tap on the row would reach both.
    .menuStyle(.button)
    .buttonStyle(.plain)
  }
}

/// The small line above the list for a server with a problem: "Can't reach Work" with Retry, or
/// "Work needs sign-in" with Sign in.
struct ServerNoticeRow: View {
  let notice: ServerNotice
  let buttonTapped: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      Text(notice.text)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      if notice.isRetrying {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Retrying")
      } else {
        Button(notice.buttonTitle, action: buttonTapped)
          .fontWeight(.semibold)
          .foregroundStyle(Color.hermesAccent)
          .buttonStyle(.borderless)
          .accessibilityLabel("\(notice.buttonTitle), \(notice.name)")
      }
    }
    .font(.footnote)
  }
}

/// The line above the list for a chat a notification or a widget asked for that is not loaded:
/// the servers are being asked, or none has it.
struct ChatLookupRow: View {
  let status: ChatLookupStatus
  let dismissButtonTapped: () -> Void

  var body: some View {
    HStack(spacing: 8) {
      if status == .looking {
        ProgressView()
          .controlSize(.small)
          .accessibilityHidden(true)
      } else {
        Image(systemName: "questionmark.bubble")
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
      }
      Text(status.text)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 8)
      if status != .looking {
        Button("Dismiss", systemImage: "xmark", action: dismissButtonTapped)
          .labelStyle(.iconOnly)
          .foregroundStyle(.secondary)
          .buttonStyle(.borderless)
      }
    }
    .font(.footnote)
  }
}
