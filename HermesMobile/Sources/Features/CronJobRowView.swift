import HermesKit
import SwiftUI

/// One cron *job* row: state dot, title, the status caption (`CronJob.statusCaption` — the state
/// in words, or the next-run countdown from the same `now` the row timestamps use, refreshed by
/// the poll with no per-second ticker; overdue tinted orange), where the job lives when the list
/// shows more than one server or profile, and a disclosure chevron for the runs.
struct CronJobRowView: View {
  let job: CronJob
  var now: Date = Date()
  /// The server and profile the job belongs to; empty when the list has nothing to tell apart.
  var origin = SessionOrigin()
  var isExpanded = false

  var body: some View {
    let caption = job.statusCaption(now: now)
    HStack(spacing: 10) {
      Circle()
        .fill(stateColor)
        .frame(width: 8, height: 8)
      VStack(alignment: .leading, spacing: 2) {
        Text(job.title)
          .lineLimit(1)
        if let caption {
          Text(caption.text)
            .font(.caption)
            .foregroundStyle(caption.isOverdue ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .lineLimit(1)
        }
        if let label = origin.label {
          Text(label)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      Spacer()
      Image(systemName: "chevron.right")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.tertiary)
        .rotationEffect(.degrees(isExpanded ? 90 : 0))
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel(caption: caption?.text))
  }

  /// Status-pip color per job state — mirrors the desktop's `STATE_DOT` mapping, except
  /// live states are green (the desktop uses its accent, but ours is orange and would be
  /// indistinguishable from the amber paused pip): green live, amber paused, red error,
  /// gray inactive/unknown.
  private var stateColor: Color {
    switch job.effectiveState {
    case "scheduled", "running", "enabled": .green
    case "paused": .orange
    case "error": .red
    default: Color(.systemGray3) // completed / disabled / unknown
    }
  }

  /// Title, the visible status caption ("Paused", "Next in 1 hr.", "Overdue · 2 hr. ago" —
  /// so the state word is announced), the server and profile, and the disclosure state.
  private func accessibilityLabel(caption: String?) -> String {
    [job.title, caption, origin.label, isExpanded ? "expanded" : "collapsed"]
      .compactMap { $0 }
      .joined(separator: ", ")
  }
}
