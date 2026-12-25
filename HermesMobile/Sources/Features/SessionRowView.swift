import HermesKit
import SwiftUI

/// The compact one-line session row for dense surfaces — the flat cron-run fallback
/// (agents without the jobs API) and the archived sheet (interactive rows are
/// `SessionCardView` cards). Like the desktop sidebar: a human-readable name
/// (`Session.displayName`: title → preview → id) + relative age + an unread dot.
struct SessionRowView: View {
  let session: Session
  /// Reference date the timestamp is relative to (injected so it's controllable).
  var now: Date = Date()
  /// New activity since the user last opened this session.
  var isUnread: Bool = false
  /// Whether this session is pinned (shows a small pin glyph).
  var isPinned: Bool = false
  /// Whether the agent is currently working this session — renders a brand-tinted glow.
  var isActive: Bool = false
  /// The server and profile, where the list has more than one to tell apart (#63).
  var origin = SessionOrigin()

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Drives the gentle opacity pulse of the active glow (held flat when reduce-motion is on).
  @State private var pulsing = false

  private static let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.dateTimeStyle = .named
    return formatter
  }()

  var body: some View {
    // Never show the raw `session.id` as a name: with no real title (incl. the server's
    // "Untitled" placeholder), promote the first-message preview to the headline.
    // `displayName` is the shared rule (title → preview → id).
    let headline = session.displayName

    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        if isUnread {
          Circle().fill(Color.hermesAccent).frame(width: 8, height: 8)
            .accessibilityLabel("Unread")
        }
        Text(headline)
          .font(.headline)
          .fontWeight(isUnread ? .semibold : .regular)
          // Two lines for every headline, titled or promoted: one line truncates most real
          // titles, and the iPad sidebar is narrower than a phone's full width, so a single
          // line loses the part that distinguishes one session from the next.
          //
          // `fixedSize(vertical:)` is LOAD-BEARING, not decoration: in an `HStack` every child
          // is offered the stack's height, which is the tallest child's IDEAL height — one line
          // for a `Text`. Without it the headline is handed a one-line height, so it truncates
          // at the first line and `lineLimit(2)` never takes effect (the promoted-preview branch
          // carried a dead `lineLimit(2)` for exactly this reason until #80).
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
        if isPinned {
          Image(systemName: "pin.fill")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Pinned")
        }
        Spacer()
        if let updatedAt = session.updatedAt {
          Text(Self.relativeFormatter.localizedString(for: updatedAt, relativeTo: now))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      if let label = origin.label {
        Text(label)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
    .padding(.vertical, 2)
    .modifier(ActiveGlow(isActive: isActive, reduceMotion: reduceMotion, pulsing: pulsing))
    .onAppear { updatePulsing() }
    // Drive the pulse off `isActive` too: when a poll flips it true on a row that's
    // already on screen (no re-onAppear), this starts the animation; flips to false stop it.
    .onChange(of: isActive) { updatePulsing() }
    .onChange(of: reduceMotion) { updatePulsing() }
  }

  /// Start the repeating pulse while active (and motion is allowed); otherwise hold it flat.
  private func updatePulsing() {
    pulsing = isActive && !reduceMotion
  }
}

/// A subtle brand-tinted border + halo around an actively-working session row.
/// When reduce-motion is on it stays static; otherwise its opacity gently pulses.
private struct ActiveGlow: ViewModifier {
  let isActive: Bool
  let reduceMotion: Bool
  let pulsing: Bool

  func body(content: Content) -> some View {
    guard isActive else { return AnyView(content) }
    // Reduce-motion: a steady glow. Otherwise pulse between a clearly-visible resting
    // level and full intensity (the resting level is what a static render shows).
    let intensity: Double = reduceMotion ? 0.8 : (pulsing ? 1.0 : 0.7)
    return AnyView(
      content
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.hermesAccent.opacity(0.12 * intensity))
            .overlay(
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.hermesAccent.opacity(0.85 * intensity), lineWidth: 1.5)
            )
            .shadow(color: Color.hermesAccent.opacity(0.6 * intensity), radius: 8)
            // Scoped to the glow, never `withAnimation`: an endless transaction started while
            // the nav bar is being built is inherited by its buttons (#131).
            .animation(
              pulsing
                ? .easeInOut(duration: 1.1).repeatForever(autoreverses: true)
                : .easeInOut(duration: 0.2),
              value: pulsing
            )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Working")
    )
  }
}
