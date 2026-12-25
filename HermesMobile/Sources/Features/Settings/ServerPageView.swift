import ComposableArchitecture
import HermesKit
import SwiftUI

/// Settings → Servers → one server: name, sign-in, agent and its updater, profiles, push
/// plugin, Remove server. Pushed by `SettingsView`'s stack. All behavior lives in `ServerPageFeature`.
struct ServerPageView: View {
  @Bindable var store: StoreOf<ServerPageFeature>
  /// Presentation-only: the "how push works / install the plugin" info sheet.
  @State private var showingPushGuide = false

  var body: some View {
    Form {
      serverSection
      signInSection
      if store.profilesSupported { profilesSection }
      notificationsSection
      removeSection
    }
    .navigationTitle(store.info.server.displayName)
    .navigationBarTitleDisplayMode(.inline)
    .task { store.send(.task) }
    .sheet(isPresented: $showingPushGuide) {
      PushSetupGuideView(
        // Installed → the sheet asks the agent to UPDATE rather than install. It is never
        // purely informational: an installed-but-outdated plugin is exactly the case that
        // needs an action here.
        pluginInstalled: store.pushAvailable,
        // The chat opens on this page's server; without a sign-in there the button is hidden.
        onAskAgent: store.info.canAskAgent
          ? {
            showingPushGuide = false
            store.send(.askAgentToInstallTapped)
          }
          : nil
      )
    }
    .sheet(item: $store.scope(state: \.signIn, action: \.signIn)) { signInStore in
      ReauthView(store: signInStore, onCancel: { store.send(.signIn(.dismiss)) })
    }
    .sheet(item: $store.scope(state: \.addProfile, action: \.addProfile)) { addProfileStore in
      NavigationStack {
        AddProfileView(store: addProfileStore)
      }
    }
    .alert(
      "Rename profile",
      isPresented: Binding(
        get: { store.renamingProfileName != nil },
        set: { presented in if !presented { store.send(.cancelRenameProfile) } }
      )
    ) {
      TextField("Profile name", text: $store.profileRenameDraft)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      Button("Save") { store.send(.confirmRenameProfile) }
      Button("Cancel", role: .cancel) { store.send(.cancelRenameProfile) }
    } message: {
      Text(ProfileName.hint)
    }
    .bottomActionSheet($store.scope(state: \.confirmationDialog, action: \.confirmationDialog))
  }

  // MARK: Server

  private var serverSection: some View {
    Section("Server") {
      LabeledContent("Name") {
        TextField("Name", text: $store.name, prompt: Text("Optional"))
          .multilineTextAlignment(.trailing)
          .autocorrectionDisabled()
          .submitLabel(.done)
      }
      LabeledContent("Address", value: store.address)
      if let agentVersion = store.info.agentVersion {
        LabeledContent("Agent", value: agentVersion)
      }
      // Update availability / progress for the agent install (hidden when unsupported).
      AgentUpdateRows(store: store.scope(state: \.agentUpdate, action: \.agentUpdate))
    }
  }

  private var signInSection: some View {
    Section {
      LabeledContent("Sign-in", value: store.authLabel)
      // Only the token regime has a credential the user can re-paste; a password / OAuth
      // session re-authenticates through sign-in instead.
      if store.showsTokenField {
        RevealableSecureField("Session token", text: $store.token, textContentType: .password)
        Button("Save token") { store.send(.saveTokenTapped) }
          .disabled(!store.canSaveToken)
        if store.savedConfirmation {
          Label("Token saved", systemImage: "checkmark.circle")
            .foregroundStyle(.green).font(.footnote)
        }
      }
      if let problem = store.info.problem {
        ServerProblemLabel(problem: problem)
      }
      if store.info.problem == .needsSignIn {
        Button("Sign in") { store.send(.signInTapped) }
      } else {
        Button("Reconnect") { store.send(.reconnectTapped) }
          .disabled(store.reconnect == .connecting)
        switch store.reconnect {
        case .idle:
          EmptyView()
        case .connecting:
          Label("Connecting…", systemImage: "arrow.triangle.2.circlepath")
            .foregroundStyle(.secondary).font(.footnote)
        case .connected:
          Label("Connected", systemImage: "checkmark.circle")
            .foregroundStyle(.green).font(.footnote)
        }
      }
    } footer: {
      if store.showsTokenField {
        Text("Re-paste the stable token if it changed on the server.")
      }
    }
  }

  // MARK: Profiles

  private var profilesSection: some View {
    Section {
      ForEach(store.profiles) { profile in
        profileRow(profile)
      }
      Button {
        store.send(.addProfileTapped)
      } label: {
        Label("Add profile", systemImage: "plus")
      }
      if let error = store.profilesError {
        Label(error, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange).font(.footnote)
      }
    } header: {
      Text("Profiles")
    } footer: {
      Text("The default profile can't be renamed or deleted.")
    }
  }

  @ViewBuilder
  private func profileRow(_ profile: Profile) -> some View {
    if profile.isDefault {
      LabeledContent(profile.name, value: "Default")
    } else if store.pendingProfileRenames[id: profile.id] != nil {
      LabeledContent(profile.name, value: "Renaming…")
    } else {
      HStack {
        Text(profile.name)
        Spacer()
        Menu {
          Button {
            store.send(.renameProfileTapped(name: profile.name))
          } label: {
            Label("Rename", systemImage: "pencil")
          }
          Button(role: .destructive) {
            store.send(.deleteProfileTapped(name: profile.name))
          } label: {
            Label("Delete", systemImage: "trash")
          }
        } label: {
          Image(systemName: "ellipsis.circle")
            .imageScale(.large)
        }
        .accessibilityLabel("Edit \(profile.name)")
      }
    }
  }

  // MARK: Notifications

  private var notificationsSection: some View {
    Section {
      if store.pushAvailable, let version = store.pushPlugin?.version {
        LabeledContent("Push plugin", value: version)
      }
      pluginUpdateRows
      if store.pushAvailable {
        Button("Send test notification") { store.send(.sendTestPushTapped) }
          .disabled(store.testPushStatus == .sending)
        testPushRow
        Button("How push notifications work") { showingPushGuide = true }
          .font(.footnote)
      } else {
        Label("Notifications aren't available on this server", systemImage: "bell.slash")
          .foregroundStyle(.secondary).font(.footnote)
        Button("How to enable push notifications") { showingPushGuide = true }
      }
    } header: {
      Text("Notifications")
    } footer: {
      if !store.pushAvailable {
        Text("Needs the hermes-push plugin running on your agent.")
      }
    }
  }

  /// Plugin update, offered above the test button because an out-of-date plugin sends pushes
  /// the user is actively complaining about. Shown whether or not push is currently
  /// available — an installed-but-disabled plugin is still worth updating.
  @ViewBuilder
  private var pluginUpdateRows: some View {
    if store.pluginUpdateAvailable {
      VStack(alignment: .leading, spacing: 4) {
        Label("Plugin update available", systemImage: "arrow.down.circle")
          .font(.subheadline.weight(.semibold))
        Text(pluginUpdateExplanation)
          .font(.footnote).foregroundStyle(.secondary)
      }
      Button("Update plugin") { store.send(.updatePluginTapped) }
        .disabled(store.pluginUpdate == .updating)
    } else if store.pluginUpdateNeedsManualSteps {
      // Out of date but the agent can't pull it (pip install / hand-copied directory), so
      // a button here would only 400. Route to the guide, which offers the chat prompt.
      VStack(alignment: .leading, spacing: 4) {
        Label("Plugin update available", systemImage: "arrow.down.circle")
          .font(.subheadline.weight(.semibold))
        Text("\(pluginUpdateExplanation) This copy can't be updated from the app — ask your agent to update it.")
          .font(.footnote).foregroundStyle(.secondary)
      }
      Button("How to update the plugin") { showingPushGuide = true }
        .font(.footnote)
    }
    switch store.pluginUpdate {
    case .idle:
      EmptyView()
    case .updating:
      Label("Updating…", systemImage: "arrow.triangle.2.circlepath")
        .foregroundStyle(.secondary).font(.footnote)
    case .updated:
      // A pull only changes files on disk — the running agent keeps the old code loaded.
      // This restart notice is the whole point of the success state; don't soften it.
      Label(
        "Plugin updated. Restart your Hermes agent to apply it.",
        systemImage: "exclamationmark.arrow.triangle.2.circlepath"
      )
      .foregroundStyle(.orange).font(.footnote)
    case .alreadyCurrent:
      Label("Plugin is already up to date", systemImage: "checkmark.circle")
        .foregroundStyle(.green).font(.footnote)
    case let .failed(reason):
      Label(reason, systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange).font(.footnote)
    }
  }

  @ViewBuilder
  private var testPushRow: some View {
    switch store.testPushStatus {
    case .idle:
      EmptyView()
    case .sending:
      Label("Sending…", systemImage: "paperplane")
        .foregroundStyle(.secondary).font(.footnote)
    case .sent:
      Label("Test notification sent", systemImage: "checkmark.circle")
        .foregroundStyle(.green).font(.footnote)
    case .failed:
      Label("Couldn't send test notification", systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange).font(.footnote)
    }
  }

  // MARK: Remove

  private var removeSection: some View {
    Section {
      Button("Remove server", role: .destructive) { store.send(.removeServerTapped) }
    } footer: {
      Text("Signs you out and removes this server from the app. Its chats stay on the server.")
    }
  }

  /// Why the update matters, naming both versions when the agent reported one. Kept in the
  /// view because it is pure display copy — the decision to show it lives in the reducer.
  private var pluginUpdateExplanation: String {
    let latest = PushSetup.minimumPluginVersion
    let reason = "Older versions send a “Turn complete” push each time a delegated subagent finishes."
    guard let installed = store.pushPlugin?.version else {
      return "Update to \(latest). \(reason)"
    }
    return "Installed \(installed), latest \(latest). \(reason)"
  }
}
