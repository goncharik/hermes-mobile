import ComposableArchitecture
import HermesKit
import SwiftUI
import UIKit

/// The Settings tab: one `Form` in six groups (Servers, App, Notifications, Feedback, About,
/// Sign out). Its rows push sub-screens through the reducer-owned `path` — the view owns
/// the `NavigationStack`, so its host (`AppView`, which layers it over the session list's
/// stack — never inside it) must not wrap it in another one.
struct SettingsView<BottomBar: View>: View {
  @Bindable var store: StoreOf<SettingsFeature>
  /// The home tab bar, inset at the bottom of the Form ROOT only — so a pushed sub-screen
  /// covers it, like the session list's bar under a pushed chat.
  @ViewBuilder var bottomBar: () -> BottomBar

  var body: some View {
    NavigationStack(path: $store.scope(state: \.path, action: \.path)) {
      form
    } destination: { pathStore in
      switch pathStore.case {
      case let .appIcon(store):
        AppIconPickerView(store: store)
      case let .diagnostics(store):
        DiagnosticsView(store: store)
      case .acknowledgements:
        AcknowledgementsView()
      case let .server(store):
        ServerPageView(store: store)
      }
    }
    // On the stack, not the Form: the root's `.task` would re-fire on every pop back from a
    // sub-screen and re-probe the agent.
    .task { store.send(.task) }
  }

  private var form: some View {
    Form {
      serversSection
      appSection
      notificationsSection
      liveActivitySection
      feedbackSection
      aboutSection
      signOutSection
    }
    .navigationTitle("Settings")
    .navigationBarTitleDisplayMode(.inline)
    .safeAreaInset(edge: .bottom) {
      bottomBar()
    }
  }

  // MARK: Servers

  private var serversSection: some View {
    Section("Servers") {
      ForEach(store.servers) { server in
        ServerRow(server: server) {
          store.send(.serverRowTapped(server.id))
        }
      }
    }
  }

  // MARK: App

  private var appSection: some View {
    Section("App") {
      SettingsNavigationRow(
        title: "App Icon",
        value: store.selectedAppIconLabel,
        thumbnail: store.selectedAppIconOption?.previewAsset
      ) {
        store.send(.appIconRowTapped)
      }
      if store.offersSwipeActionPicker {
        Picker(
          "Default swipe action",
          selection: Binding(
            get: { store.defaultSwipeAction },
            set: { store.send(.defaultSwipeActionChanged($0)) }
          )
        ) {
          Text("Archive").tag(SessionSwipeAction.archive)
          Text("Delete").tag(SessionSwipeAction.delete)
        }
      }
    }
  }

  // MARK: Notifications

  private var notificationsSection: some View {
    Section {
      Toggle(
        "Notify me about approvals",
        isOn: Binding(
          get: { store.notificationsEnabled },
          set: { store.send(.notificationsToggled($0)) }
        )
      )
      if store.notificationsDenied {
        VStack(alignment: .leading, spacing: 4) {
          Label("Notifications are turned off", systemImage: "bell.slash")
            .foregroundStyle(.orange).font(.footnote)
          if let url = URL(string: UIApplication.openSettingsURLString) {
            Link("Enable in iOS Settings", destination: url)
              .font(.footnote)
          }
        }
      }
    } header: {
      Text("Notifications")
    } footer: {
      Text("Get a push when Hermes needs your approval, even while the app is closed. Each server needs the hermes-push plugin; see its page under Servers.")
    }
  }

  /// The Live Activity rows (#138): the second, headerless half of the Notifications group,
  /// so they get their own footer and show whether or not push is available (the activity
  /// is local, no plugin involved). "Show session titles" exists only while it is on.
  private var liveActivitySection: some View {
    Section {
      Toggle(
        "Live Activity",
        isOn: Binding(
          get: { store.liveActivityEnabled },
          set: { store.send(.liveActivityToggled($0)) }
        )
      )
      if store.liveActivityEnabled {
        Toggle(
          "Show session titles",
          isOn: Binding(
            get: { store.liveActivityShowsTitles },
            set: { store.send(.liveActivityShowsTitlesToggled($0)) }
          )
        )
      }
    } footer: {
      if store.liveActivitiesAllowedBySystem {
        Text("Shows running agents on the Lock Screen and in the Dynamic Island.")
      } else {
        Text("Live Activities are turned off for Hermes in iOS Settings.")
      }
    }
  }

  // MARK: Feedback

  private var feedbackSection: some View {
    Section("Feedback") {
      ExternalLinkRow(title: "Report a bug", destination: store.reportBugURL)
      ExternalLinkRow(title: "Request a feature", destination: store.requestFeatureURL)
      // Hidden until the app is live on the App Store (`AppStoreIdentity.appID`).
      if let rateApp = FeedbackLinks.rateApp {
        ExternalLinkRow(title: "Rate Hermes Mobile", destination: rateApp)
      }
      ExternalLinkRow(title: "All issues on GitHub", destination: FeedbackLinks.allIssues)
    }
  }

  // MARK: About

  private var aboutSection: some View {
    Section("About") {
      if let versionLabel = store.versionLabel {
        Text(versionLabel)
      }
      ExternalLinkRow(title: "GitHub repository", destination: FeedbackLinks.repository)
      ExternalLinkRow(title: "Hermes Agent", destination: FeedbackLinks.hermesAgent)
      ExternalLinkRow(title: "Privacy policy", destination: FeedbackLinks.privacyPolicy)
      SettingsNavigationRow(title: "Acknowledgements") {
        store.send(.acknowledgementsRowTapped)
      }
      SettingsNavigationRow(title: "Diagnostics") {
        store.send(.diagnosticsRowTapped)
      }
    }
  }

  // MARK: Sign out

  private var signOutSection: some View {
    Section {
      Button("Sign out", role: .destructive) {
        store.send(.clearTokenTapped)
      }
    } footer: {
      Text("Removes this server's credentials and cached chats from this device and returns to the connection screen.")
    }
  }
}

extension SettingsView where BottomBar == EmptyView {
  /// Settings with no bottom bar (the snapshot tests render the Form on its own).
  init(store: StoreOf<SettingsFeature>) {
    self.init(store: store, bottomBar: { EmptyView() })
  }
}
