import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

@MainActor
struct AddProfileFeatureTests {
  private let connection = ServerConnection(baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok")

  @Test func invalidNameSetsNameErrorAndBlocksCreate() async {
    let store = TestStore(initialState: AddProfileFeature.State(connection: connection)) {
      AddProfileFeature()
    }
    store.exhaustivity = .off

    await store.send(.binding(.set(\.name, "testOS"))) {
      $0.name = "testOS"
    }
    #expect(store.state.nameError == ProfileName.hint)
    #expect(store.state.canCreate == false)
  }

  @Test func validNameEnablesCreate() async {
    let store = TestStore(initialState: AddProfileFeature.State(connection: connection)) {
      AddProfileFeature()
    }
    store.exhaustivity = .off

    await store.send(.binding(.set(\.name, "work"))) {
      $0.name = "work"
    }
    #expect(store.state.nameError == nil)
    #expect(store.state.canCreate == true)
  }

  @Test func emptyNameHasNoErrorButCannotCreate() {
    let state = AddProfileFeature.State(connection: connection)
    #expect(state.nameError == nil)
    #expect(state.canCreate == false)
  }

  @Test func createSuccessWithBlankSoulSkipsUpdateSoul() async {
    let createdName = LockIsolated<String?>(nil)
    let soulCalled = LockIsolated(false)
    var state = AddProfileFeature.State(connection: connection)
    state.name = "work"
    state.soul = "   " // blank after trimming

    let store = TestStore(initialState: state) {
      AddProfileFeature()
    } withDependencies: {
      $0.hermesProfiles.create = { @Sendable _, name, _ in createdName.setValue(name) }
      $0.hermesProfiles.updateSoul = { @Sendable _, _, _ in soulCalled.setValue(true) }
    }

    await store.send(.createTapped) {
      $0.isCreating = true
    }
    await store.receive(\.createResponse.success) {
      $0.isCreating = false
    }
    await store.receive(\.delegate.created)

    #expect(createdName.value == "work")
    #expect(soulCalled.value == false) // blank soul → no updateSoul call
  }

  @Test func createSuccessWithSoulCallsUpdateSoul() async {
    let soul = LockIsolated<(String, String)?>(nil)
    var state = AddProfileFeature.State(connection: connection)
    state.name = "work"
    state.soul = "You are helpful."

    let store = TestStore(initialState: state) {
      AddProfileFeature()
    } withDependencies: {
      $0.hermesProfiles.create = { @Sendable _, _, _ in }
      $0.hermesProfiles.updateSoul = { @Sendable _, name, content in soul.setValue((name, content)) }
    }

    await store.send(.createTapped) {
      $0.isCreating = true
    }
    await store.receive(\.createResponse.success) {
      $0.isCreating = false
    }
    await store.receive(\.delegate.created)

    #expect(soul.value?.0 == "work")
    #expect(soul.value?.1 == "You are helpful.")
  }

  @Test func createServer400SetsErrorBannerAndClearsCreating() async {
    var state = AddProfileFeature.State(connection: connection)
    state.name = "test"

    let store = TestStore(initialState: state) {
      AddProfileFeature()
    } withDependencies: {
      $0.hermesProfiles.create = { @Sendable _, _, _ in throw RESTError.server(status: 400) }
    }

    await store.send(.createTapped) {
      $0.isCreating = true
    }
    await store.receive(\.createResponse.failure) {
      $0.isCreating = false
      $0.errorBanner = RESTError.server(status: 400).message
    }
  }

  @Test func cancelTappedDismissesTheSheet() async {
    let dismissed = LockIsolated(false)
    let store = TestStore(initialState: AddProfileFeature.State(connection: connection)) {
      AddProfileFeature()
    } withDependencies: {
      $0.dismiss = DismissEffect { dismissed.setValue(true) }
    }

    await store.send(.cancelTapped)
    #expect(dismissed.value == true)
  }

  // MARK: The Server row (#63)

  private static let home = Server(id: .test, name: "Home", address: "http://mac.tailnet:9119")
  private static let work = Server(id: .other, name: "Work", address: "http://work.tailnet:9119")
  private var workConnection: ServerConnection {
    ServerConnection(
      serverID: .other, baseURL: URL(string: Self.work.address)!, auth: .token("tok2")
    )
  }

  /// The session list with Home and Work, both signed in; each has profiles unless told otherwise.
  private func list(
    _ servers: [Server] = [home, work], filter: SessionFilter = .all,
    withProfiles: Set<ServerID> = [.test, .other], lastUsed: ServerID? = nil,
    prepare: @escaping (inout DependencyValues) -> Void = { _ in }
  ) -> StoreOf<SessionListFeature> {
    let preferences = PreferencesClient.inMemory()
    preferences.saveServers(servers)
    if let lastUsed { preferences.rememberNewChat(on: lastUsed, profileName: "default") }
    var state = SessionListFeature.State(
      connection: connection, servers: servers, filter: filter,
      profiles: [Profile(name: "default", isDefault: true)], profilesSupported: true
    )
    for server in servers {
      state.servers[id: server.id]?.connection = server.id == .test ? connection : workConnection
      state.servers[id: server.id]?.profilesSupported = withProfiles.contains(server.id)
    }
    return Store(initialState: state) {
      SessionListFeature()
    } withDependencies: {
      $0.preferences = preferences
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.continuousClock = TestClock()
      $0.hermesProfiles.list = { @Sendable _ in
        [Profile(name: "default", isDefault: true), Profile(name: "job")]
      }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in [] }
      prepare(&$0)
    }
  }

  @Test func serverRowStartsOnThePillsServer() {
    // The pill's server wins over the last used one.
    let store = list(filter: SessionFilter(serverID: .other), lastUsed: .test)
    store.send(.addProfileTapped)
    #expect(store.addProfile?.showsServerRow == true)
    #expect(store.addProfile?.servers.map(\.name) == ["Home", "Work"])
    #expect(store.addProfile?.serverID == .other)
  }

  @Test func serverRowStartsOnTheLastUsedServer() {
    let store = list(lastUsed: .other)
    store.send(.addProfileTapped)
    #expect(store.addProfile?.serverID == .other)

    // Nothing used yet: the first one.
    let fresh = list()
    fresh.send(.addProfileTapped)
    #expect(fresh.addProfile?.serverID == .test)
  }

  /// Settings opened on Work's page: the screen starts there, whatever the pills show.
  @Test func serverRowStartsOnTheSettingsPagesServer() async {
    let store = list(filter: SessionFilter(serverID: .test), lastUsed: .test) {
      $0.keychain.loadSession = { @Sendable _ in .token("tok2") }
      $0.hermesREST.status = { @Sendable _ in ServerStatus() }
      $0.hermesREST.validateConnection = { @Sendable _ in }
      $0.hermesREST.pushPluginInfo = { @Sendable _ in PushPluginInfo(status: .unknown) }
      $0.push = PushClient.inMemory().client
    }
    store.send(.selectTab(.settings))
    store.send(.settings(.presented(.serverRowTapped(.other))))
    guard let page = store.settings?.path.ids.last else {
      Issue.record("no page is open")
      return
    }
    store.send(.settings(.presented(.path(.element(id: page, action: .server(.addProfileTapped))))))
    let screen = store.settings?.path[id: page, case: \.server]?.addProfile
    #expect(screen?.serverID == .other)
    #expect(screen?.showsServerRow == true)
    #expect(screen?.servers.map(\.name) == ["Home", "Work"])
  }

  @Test func serverRowIsHiddenWithOneServer() {
    let store = list([Self.home])
    store.send(.addProfileTapped)
    #expect(store.addProfile?.showsServerRow == false)
    #expect(store.addProfile?.serverID == .test)
  }

  @Test func serversWithoutProfilesAreNotOffered() {
    // Not even when the pills or the last new chat point at one.
    let store = list(filter: SessionFilter(serverID: .other), withProfiles: [.test], lastUsed: .other)
    store.send(.addProfileTapped)
    #expect(store.addProfile?.servers.map(\.name) == ["Home"])
    #expect(store.addProfile?.serverID == .test)
  }

  /// Created on the server chosen in the row, and both pills show the new profile.
  @Test func theProfileIsCreatedOnTheChosenServerAndThePillsSwitchToIt() async {
    let created = LockIsolated<[String]>([])
    let store = list(filter: SessionFilter(serverID: .test)) {
      $0.hermesProfiles.create = { @Sendable connection, name, _ in
        created.withValue { $0.append("\(connection.serverID.rawValue) \(name)") }
      }
    }
    store.send(.addProfileTapped)
    store.send(.addProfile(.presented(.binding(.set(\.serverID, .other)))))
    store.send(.addProfile(.presented(.binding(.set(\.name, "job")))))
    store.send(.addProfile(.presented(.createTapped)))
    await waitUntil { store.addProfile == nil }
    #expect(created.value == ["server-2 job"])
    #expect(store.filter == SessionFilter(serverID: .other, profileName: "job"))
    #expect(store.serverPillTitle == "Work")
    #expect(store.profilePillTitle == "job")
    // The server's own answer keeps the choice.
    await waitUntil { !store.isLoading }
    #expect(store.filter == SessionFilter(serverID: .other, profileName: "job"))
  }

  @Test func aFailedCreateKeepsTheText() async {
    let store = list {
      $0.hermesProfiles.create = { @Sendable _, _, _ in
        throw RESTError.server(status: 400, detail: "Name taken")
      }
    }
    store.send(.addProfileTapped)
    store.send(.addProfile(.presented(.binding(.set(\.serverID, .other)))))
    store.send(.addProfile(.presented(.binding(.set(\.name, "job")))))
    store.send(.addProfile(.presented(.binding(.set(\.soul, "Be brief")))))
    store.send(.addProfile(.presented(.createTapped)))
    await waitUntil { store.addProfile?.errorBanner != nil }
    #expect(store.addProfile?.errorBanner == "Name taken")
    #expect(store.addProfile?.isCreating == false)
    #expect(store.addProfile?.name == "job")
    #expect(store.addProfile?.soul == "Be brief")
    #expect(store.addProfile?.serverID == .other)
    #expect(store.filter == .all)
  }
}
