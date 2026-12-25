import HermesKit
import SwiftUI

/// The empty-chat hero (#80): shown in place of the transcript while
/// `ChatFeature.State.showsEmptyHero` is true. The wordmark, centered in the transcript's region,
/// over one of two things:
///
/// - a NEW chat (`prompt`, #63) asks "What do you want to make with <profile>?" and names the
///   server under it; both are menus that choose where the chat will be created;
/// - an existing chat without messages shows the tagline of the Hermes desktop app.
///
/// Draws only: what the prompt says, what the menus offer and whether they work is
/// `ChatFeature.State.newChatPrompt` in HermesKit (unit-tested), and `ChatView` swaps the REGION;
/// `CollectionTranscriptView` stays the only transcript renderer.
///
/// Type: the wordmark uses the system serif design with wide tracking rather than the
/// desktop's licensed face (not shipped here). Everything scales with Dynamic Type and wraps
/// rather than truncating; text taller than the region scrolls. Colour: the wordmark is the
/// brand accent (`Color.hermesAccent`, one fixed value that reads on both appearances), the rest
/// is semantic, so light/dark come for free.
///
/// The hero is greedy in both axes (`maxWidth`/`maxHeight: .infinity`) so it occupies exactly
/// the slot the transcript would — the composer stays pinned to the bottom and the
/// approval-card `layoutPriority` rule in `ChatView` keeps working unchanged.
struct ChatEmptyHeroView: View {
  /// The one tagline. Kept as a constant so changing the copy is a one-line edit + re-record.
  static let tagline = "Start a conversation with your agent."

  /// The wordmark, spelled once. Rendered with tracking, so the spaces are real characters
  /// and VoiceOver reads two words.
  static let wordmark = "HERMES AGENT"

  /// `nil` = an existing chat without messages.
  var prompt: NewChatPrompt?
  var onProfile: (String) -> Void = { _ in }
  var onServer: (ServerID) -> Void = { _ in }

  var body: some View {
    // A large text size, or the keyboard on a small phone, can leave less height than the text
    // needs: then it scrolls instead of being cut off.
    ViewThatFits(in: .vertical) {
      content
      ScrollView { content }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var content: some View {
    VStack(spacing: 12) {
      if let prompt {
        title
        question(prompt)
        if let server = prompt.server {
          serverMenu(server, prompt)
        }
      } else {
        // One VoiceOver element: "HERMES AGENT, Start a conversation with your agent."
        VStack(spacing: 12) {
          title
          Text(Self.tagline)
            .font(.body)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .multilineTextAlignment(.center)
    // Wrap, never truncate, when accessibility sizes outgrow the column.
    .fixedSize(horizontal: false, vertical: true)
    .padding(.horizontal, 24)
    .frame(maxWidth: .infinity)
  }

  private var title: some View {
    Text(Self.wordmark)
      .font(.system(.largeTitle, design: .serif).weight(.semibold))
      .tracking(4)
      .foregroundStyle(Color.hermesAccent)
  }

  /// The whole question is the menu's label: the name has to wrap with the sentence, and a word
  /// alone is a small target.
  @ViewBuilder
  private func question(_ prompt: NewChatPrompt) -> some View {
    if let profileName = prompt.profileName {
      Menu {
        Picker("Profile", selection: Binding(get: { profileName }, set: onProfile)) {
          ForEach(prompt.profiles) { Text($0.name).tag($0.name) }
        }
        .pickerStyle(.inline)
      } label: {
        questionText(
          Text("What do you want to make with \(Text(profileName).underline(color: .secondary))?")
        )
      }
      .buttonStyle(.plain)
      .disabled(!prompt.isEnabled)
      .accessibilityHint("Chooses the profile of this chat")
    } else {
      questionText(Text("What do you want to make?"))
    }
  }

  private func questionText(_ text: Text) -> some View {
    text
      .font(.title2.weight(.semibold))
      .foregroundStyle(Color.primary)
      .contentShape(.rect)
  }

  /// One `Text` with its symbols inline, so a long address wraps as a sentence does. The
  /// no-break spaces keep each symbol on the line of the word next to it.
  private func serverMenu(_ server: Server, _ prompt: NewChatPrompt) -> some View {
    let laptop = Image(systemName: "laptopcomputer").symbolRenderingMode(.monochrome)
    let chevron = Text(Image(systemName: "chevron.right")).font(.footnote)
    return Menu {
      Picker("Server", selection: Binding(get: { server.id }, set: onServer)) {
        ForEach(prompt.servers) { Text($0.shortName).tag($0.id) }
      }
      .pickerStyle(.inline)
    } label: {
      Text("\(laptop)\u{00A0}on \(server.shortName)\u{00A0}\u{2060}\(chevron)")
        .font(.body)
        .foregroundStyle(Color.secondary)
        .padding(.vertical, 12)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(!prompt.isEnabled)
    .accessibilityLabel("On server \(server.shortName)")
    .accessibilityHint("Chooses the server of this chat")
  }
}

#Preview("New chat") {
  ChatEmptyHeroView(prompt: NewChatPrompt(
    profileName: "default", profiles: [Profile(name: "default", isDefault: true)]
  ))
}

#Preview("Existing chat") {
  ChatEmptyHeroView()
}
