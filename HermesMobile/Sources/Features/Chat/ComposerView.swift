import HermesKit
import SwiftUI

/// The message composer: a growing text field above a toolbar row with a model/reasoning
/// chip (tappable → picker), a voice button, and a send/interrupt button in the Hermes
/// brand colour. While recording (#7) the field is replaced by a live waveform, elapsed
/// time, and cancel/stop controls.
struct ComposerView: View {
  @Binding var text: String
  @State private var approvalModeMenuPresented = false
  let isSending: Bool
  let canSend: Bool
  /// Mid-turn queueability (#66, `ChatFeature.State.canQueue`): true when the composer
  /// holds content that a mid-turn send would QUEUE. Drives the Stop→send swap — the red
  /// Stop shows only while sending with nothing queueable, so typing brings the send
  /// arrow back (and a blocking card, which suppresses queuing, brings Stop back).
  /// Defaulted so the snapshot call sites stay unchanged.
  var canQueue: Bool = false
  let model: String?
  let reasoningEffort: String?
  /// Context-window usage (#4): a compact gauge beside the model chip. Hidden when nil or
  /// when the usage has no usable label.
  var usage: Usage? = nil
  /// Profile-scoped approval policy shown by the lightning menu. `nil` means the gateway has
  /// not confirmed a recognized policy on desktop contract 3+, so the control stays hidden.
  var approvalMode: ApprovalMode? = nil
  var approvalModePending: Bool = false
  /// Voice-input state (#7): drives whether the composer shows text entry or the recorder.
  var recording: ChatFeature.State.RecordingState = .idle
  var waveformLevels: [Float] = []
  var recordingSeconds: Int = 0
  /// Attachments (#8): hide the attach control when the agent can't accept uploads.
  var attachmentsSupported: Bool = true
  var attachments: [ComposerAttachment] = []
  /// Identity of the blocking card standing over the chat, if any — raising one hands the
  /// keyboard back so the card gets the fixed region (#65). See
  /// `ComposerTextView.blockingCardToken`. The composer is **not** disabled: only Send is
  /// (`canSend` is false while a card stands), so the field stays available for a draft.
  var blockingCardToken: Int? = nil
  /// New-chat focus (#187): `ChatFeature.State.composerFocusToken` — the field takes focus
  /// once per value. See `ComposerTextView.focusRequestToken`.
  var focusRequestToken: Int? = nil
  /// The field acted on `focusRequestToken` (→ `composerFocusRequestHandled(token:)`).
  var onFocusRequestHandled: (Int) -> Void = { _ in }
  /// Read replies aloud (#74): the device-local auto-speak toggle's current value, and
  /// whether to offer it at all (`ChatFeature.State.ttsSupported` — hidden once the agent
  /// answers `speak` with a missing-endpoint verdict). Desktop keeps the toggle in its voice
  /// menu; the phone's mic is a direct button, so it is a standalone composer control.
  var autoSpeak: Bool = false
  var showsAutoSpeak: Bool = true
  let onModelTap: () -> Void
  var onApprovalModeSelected: (ApprovalMode) -> Void = { _ in }
  let onSend: () -> Void
  let onInterrupt: () -> Void
  var onVoiceTap: () -> Void = {}
  var onToggleAutoSpeak: () -> Void = {}
  var onCancelRecording: () -> Void = {}
  var onAttachPhotos: () -> Void = {}
  var onAttachCamera: () -> Void = {}
  var onAttachFiles: () -> Void = {}
  var onRemoveAttachment: (ComposerAttachment.ID) -> Void = { _ in }
  /// A paste has been claimed and its providers are loading (#54) — fires before
  /// `onPasteImages` so the reducer can hold Send down for the async window.
  var onPasteBegan: () -> Void = {}
  /// Images pasted into the input itself (#54) — the fourth attachment source, already
  /// loaded by `ComposerTextView`'s coordinator. Defaulted so the snapshot call sites (which
  /// never paste) stay unchanged.
  var onPasteImages: (PickedBatch) -> Void = { _ in }

  /// The least of the model name the one-row toolbar must still show ("claude…") before it
  /// falls back to two rows (#192). Scales with the chip's footnote text.
  @ScaledMetric(relativeTo: .footnote) private var modelLabelFloor: CGFloat = 48
  /// At accessibility text sizes height is the scarce resource (a raised prompt card shares the
  /// fixed region with the composer), so the toolbar never takes a second row there and the
  /// effort truncates instead of holding its width.
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    Group {
      if recording.isBusy {
        recordingBar
      } else {
        textComposer
      }
    }
    .padding(12)
    .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
    .padding(.horizontal)
    .padding(.vertical, 8)
  }

  private var textComposer: some View {
    VStack(spacing: 10) {
      if !attachments.isEmpty { attachmentChips }
      // A `UITextView`-backed field rather than `TextField(axis: .vertical)`: only UIKit
      // exposes the paste hooks an image paste needs (#54). Placeholder and 1–6 line growth are
      // parity with what it replaced (all defaulted on the type); Return inserts a newline and
      // `sendButton` is the only way to submit (#70).
      ComposerTextView(
        text: $text,
        // Same capability gate as the paperclip: no Paste offer for an image-only clipboard
        // when the agent can't accept uploads.
        attachmentsSupported: attachmentsSupported,
        blockingCardToken: blockingCardToken,
        focusRequestToken: focusRequestToken,
        onFocusRequestHandled: onFocusRequestHandled,
        onPasteBegan: onPasteBegan,
        onPasteImages: onPasteImages
      )

      // One row while the chip keeps at least `modelLabelFloor` of its model name beside every
      // control; otherwise (#192: a narrow window with the usage ring, approval bolt and
      // read-aloud toggle all showing) the chip and ring take their own line above the
      // buttons, instead of the chip wrapping its effort or pushing the buttons out.
      ComposerToolbarLayout(allowsTwoRows: !dynamicTypeSize.isAccessibilitySize) {
        HStack(spacing: 12) {
          // The chip claims its width before the ring, so the model name shows in full when
          // there's room (it truncated even with space to spare otherwise).
          modelChip
            .layoutPriority(1)
          if let usage { ContextUsageRing(usage: usage) }
        }
        HStack(spacing: 12) { composerButtons }
      }
    }
  }

  @ViewBuilder
  private var composerButtons: some View {
    if approvalMode != nil { approvalModeButton }
    if showsAutoSpeak { autoSpeakButton }
    if attachmentsSupported { attachButton }
    voiceButton
    sendButton
  }

  private var attachmentChips: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(attachments) { attachment in
          AttachmentChip(attachment: attachment) { onRemoveAttachment(attachment.id) }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var attachButton: some View {
    Menu {
      Button { onAttachPhotos() } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
      Button { onAttachCamera() } label: { Label("Camera", systemImage: "camera") }
      Button { onAttachFiles() } label: { Label("Files", systemImage: "folder") }
    } label: {
      Image(systemName: "paperclip")
        .font(.title3)
        .foregroundStyle(.secondary)
    }
    // Menu tints its label with the accent by default; pin it to match the mic button.
    .tint(.secondary)
    .accessibilityLabel("Add attachment")
  }

  /// The "Read replies aloud" toggle (#74) — desktop's Volume2 / VolumeX pair, lit in the
  /// accent while on. The label names the action a tap performs, as desktop's does.
  private var autoSpeakButton: some View {
    Button(action: onToggleAutoSpeak) {
      // Both glyphs are laid out and only one is visible: the button keeps the wider glyph's
      // width in either state, so a tap never reflows (re-truncates) the model chip beside it.
      ZStack {
        Image(systemName: "speaker.wave.2.fill").opacity(autoSpeak ? 1 : 0)
        Image(systemName: "speaker.slash").opacity(autoSpeak ? 0 : 1)
      }
      .font(.title3)
    }
    .foregroundStyle(autoSpeak ? AnyShapeStyle(Color.hermesAccent) : AnyShapeStyle(.secondary))
    .accessibilityLabel(autoSpeak ? "Stop reading replies aloud" : "Read replies aloud")
    .accessibilityAddTraits(autoSpeak ? .isSelected : [])
  }

  @ViewBuilder
  private var recordingBar: some View {
    if recording == .transcribing {
      HStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text("Transcribing…").font(.callout).foregroundStyle(.secondary)
        Spacer()
      }
      .frame(minHeight: 40)
    } else {
      HStack(spacing: 12) {
        Button(action: onCancelRecording) {
          Image(systemName: "xmark").font(.body.weight(.semibold))
        }
        .foregroundStyle(.secondary)
        .accessibilityLabel("Cancel recording")

        RecordingWaveform(levels: waveformLevels)

        Text(Self.elapsed(recordingSeconds))
          .font(.callout.monospacedDigit())
          .foregroundStyle(.secondary)

        Button(action: onVoiceTap) {
          Image(systemName: "stop.circle.fill").font(.title)
        }
        .foregroundStyle(Color.hermesAccent)
        .accessibilityLabel("Stop and transcribe")
      }
      .frame(minHeight: 40)
    }
  }

  /// `m:ss` elapsed-time readout for the recorder.
  static func elapsed(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
  }

  private var modelChip: some View {
    Button(action: onModelTap) {
      // Only the model label gives way on a narrow row (#192): the effort, separator and
      // chevron hold their ideal width, so the effort never wraps ("medi-um") and the chip's
      // floor is the effort itself, never a sliver.
      HStack(spacing: 5) {
        IdealWidthCap(cap: modelLabelFloor) {
          Text(modelLabel)
            .lineLimit(1)
        }
        if let effort = reasoningEffort, !effort.isEmpty {
          Text("·").foregroundStyle(.tertiary)
            .fixedSize()
          Text(effort)
            .lineLimit(1)
            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
        }
        Image(systemName: "chevron.up.chevron.down").font(.caption2)
          .fixedSize()
      }
      .font(.footnote.weight(.medium))
      .foregroundStyle(.secondary)
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(.quaternary, in: Capsule())
    }
    .buttonStyle(.plain)
  }

  private var approvalModeButton: some View {
    Button {
      approvalModeMenuPresented.toggle()
    } label: {
      Image(systemName: approvalMode == .off ? "bolt.fill" : "bolt")
        .font(.title3)
        .foregroundStyle(approvalMode == .off ? Color.hermesAccent : .secondary)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $approvalModeMenuPresented, attachmentAnchor: .point(.top), arrowEdge: .bottom) {
      ApprovalModePopover(
        selectedMode: approvalMode,
        isPending: approvalModePending,
        onSelect: { mode in
          onApprovalModeSelected(mode)
          approvalModeMenuPresented = false
        }
      )
      .presentationCompactAdaptation(.popover)
    }
    .accessibilityLabel("Approval mode")
    .accessibilityValue(approvalMode?.title ?? "Loading")
  }

  private var voiceButton: some View {
    Button(action: onVoiceTap) {
      Image(systemName: "mic.fill").font(.title3)
    }
    .foregroundStyle(.secondary)
  }

  @ViewBuilder
  private var sendButton: some View {
    if isSending, !canQueue {
      // Mid-turn with nothing queueable: Stop. Clearing the composer always brings this
      // back, so interrupt stays reachable while a draft is parked in the field.
      Button(action: onInterrupt) {
        Image(systemName: "stop.circle.fill").font(.title)
      }
      .foregroundStyle(.red)
      .accessibilityLabel("Stop")
    } else {
      // Idle send — or, mid-turn, the same arrow now QUEUES the draft (#66); the reducer
      // branches on `isSending`/`slashExecInFlight`, the view just submits.
      Button(action: onSend) {
        Image(systemName: "arrow.up.circle.fill").font(.title)
      }
      .foregroundStyle(Color.hermesAccent)
      .disabled(!(canSend || canQueue))
      .accessibilityLabel(canQueue ? "Queue message" : "Send")
    }
  }

  private var modelLabel: String {
    if let model, !model.isEmpty { return model }
    return "Model"
  }
}

/// The composer toolbar (#192): subview 0 is the chip group (model chip + usage ring), subview 1
/// the buttons. One row — chip group leading, buttons trailing, at least `minGap` apart — while
/// the chip group's IDEAL width fits beside the buttons; otherwise the chip group takes its own
/// line above the trailing-aligned buttons. The chip's ideal width already has its model label
/// capped by `IdealWidthCap`, so the one-row test means "at least the label floor still shows".
/// A measured `Layout`, not `ViewThatFits`: the latter, holding two copies of the row, looped
/// the hosted chat's layout with the keyboard up.
private struct ComposerToolbarLayout: Layout {
  /// False keeps one row whatever the width (accessibility text sizes); the chip then gets
  /// whatever the buttons leave.
  var allowsTwoRows = true
  /// The old row's gap: two 12 pt stack spacings around an 8 pt minimum `Spacer`.
  var minGap: CGFloat = 32
  var rowSpacing: CGFloat = 10

  private func fitsOneRow(_ width: CGFloat, chip: CGSize, buttons: CGSize) -> Bool {
    !allowsTwoRows || chip.width + minGap + buttons.width <= width
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard subviews.count == 2 else { return .zero }
    let buttons = subviews[1].sizeThatFits(.unspecified)
    let chipIdeal = subviews[0].sizeThatFits(.unspecified)
    guard let width = proposal.width else {
      return CGSize(
        width: chipIdeal.width + minGap + buttons.width,
        height: max(chipIdeal.height, buttons.height)
      )
    }
    if fitsOneRow(width, chip: chipIdeal, buttons: buttons) {
      let chip = subviews[0].sizeThatFits(
        ProposedViewSize(width: max(0, width - buttons.width - minGap), height: nil))
      return CGSize(width: width, height: max(chip.height, buttons.height))
    }
    let chip = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
    return CGSize(width: width, height: chip.height + rowSpacing + buttons.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard subviews.count == 2 else { return }
    let buttons = subviews[1].sizeThatFits(.unspecified)
    let chipIdeal = subviews[0].sizeThatFits(.unspecified)
    if fitsOneRow(bounds.width, chip: chipIdeal, buttons: buttons) {
      subviews[0].place(
        at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
        proposal: ProposedViewSize(width: max(0, bounds.width - buttons.width - minGap), height: nil))
      subviews[1].place(
        at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
        proposal: ProposedViewSize(buttons))
    } else {
      subviews[0].place(
        at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
        proposal: ProposedViewSize(width: bounds.width, height: nil))
      subviews[1].place(
        at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing,
        proposal: ProposedViewSize(buttons))
    }
  }
}

/// Reports at most `cap` as its single subview's IDEAL width (an unspecified width proposal)
/// and passes every concrete proposal straight through, so `ComposerToolbarLayout` judges the
/// one-row fit by a truncated model label while the row still lays the label out at full width
/// when there is room (#192).
private struct IdealWidthCap: Layout {
  let cap: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard let subview = subviews.first else { return .zero }
    let size = subview.sizeThatFits(proposal)
    guard proposal.width == nil else { return size }
    return CGSize(width: min(size.width, cap), height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
  }
}

/// Scrollable approval policy picker; the system popover supplies its glass background.
struct ApprovalModePopover: View {
  let selectedMode: ApprovalMode?
  let isPending: Bool
  let onSelect: (ApprovalMode) -> Void

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("Approval mode")
          .font(.headline)
          .foregroundStyle(.primary)
          .padding(.horizontal, 24)
          .padding(.top, 18)
          .padding(.bottom, 8)
        Text("Applies to every chat in this profile, including CLI, Telegram and cron.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 24)
          .padding(.bottom, 16)

        Divider()

        ForEach(ApprovalMode.allCases, id: \.self) { mode in
          Button { onSelect(mode) } label: {
            HStack(alignment: .top, spacing: 12) {
              VStack(alignment: .leading, spacing: 3) {
                Text(mode.title)
                  .font(.body.weight(.medium))
                  .foregroundStyle(.primary)
                Text(mode.detail)
                  .font(.footnote)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer(minLength: 8)
              if selectedMode == mode {
                Image(systemName: "checkmark")
                  .font(.body.weight(.semibold))
                  .foregroundStyle(.primary)
                  .padding(.top, 1)
                  .accessibilityHidden(true)
              }
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
          }
          .buttonStyle(.plain)
          .accessibilityElement(children: .combine)
          .accessibilityAddTraits(selectedMode == mode ? .isSelected : [])
          .disabled(isPending)
        }
      }
    }
    .scrollBounceBehavior(.basedOnSize)
    .frame(minWidth: 280, maxWidth: 340, maxHeight: 600)
  }
}

/// Live amplitude bars for the active voice recording (#7). Newest sample is on the
/// right; bars grow from the vertical center. Honors reduce-motion (no height animation).
struct RecordingWaveform: View {
  let levels: [Float]

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { geo in
      HStack(alignment: .center, spacing: 2) {
        ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
          Capsule()
            .fill(Color.hermesAccent.opacity(0.85))
            .frame(width: 2.5, height: barHeight(level, in: geo.size.height))
        }
        Spacer(minLength: 0)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .animation(reduceMotion ? nil : .linear(duration: 0.1), value: levels)
    }
    .frame(height: 28)
    .accessibilityHidden(true)
  }

  private func barHeight(_ level: Float, in height: CGFloat) -> CGFloat {
    max(3, CGFloat(min(max(level, 0), 1)) * height)
  }
}

/// A staged attachment shown above the composer input (#8): image thumbnail or a
/// file/PDF glyph, the filename, and an upload-state indicator (spinner / error) or a
/// remove button.
struct AttachmentChip: View {
  let attachment: ComposerAttachment
  let onRemove: () -> Void

  var body: some View {
    HStack(spacing: 6) {
      thumbnail
      Text(attachment.filename)
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: 120, alignment: .leading)
      trailing
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .background(.quaternary, in: .rect(cornerRadius: 10))
  }

  @ViewBuilder private var thumbnail: some View {
    switch attachment.kind {
    case .image:
      if let image = UIImage(data: attachment.data) {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
          .frame(width: 28, height: 28)
          .clipShape(.rect(cornerRadius: 5))
      } else {
        glyph("photo")
      }
    case .pdf:
      glyph("doc.richtext")
    case .file:
      glyph("doc")
    }
  }

  private func glyph(_ name: String) -> some View {
    Image(systemName: name)
      .font(.title3)
      .foregroundStyle(.secondary)
      .frame(width: 28, height: 28)
  }

  @ViewBuilder private var trailing: some View {
    switch attachment.uploadState {
    case .uploading:
      ProgressView().controlSize(.mini)
    case .failed:
      HStack(spacing: 4) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        removeButton
      }
      .font(.caption)
    case .pending, .uploaded:
      removeButton
    }
  }

  private var removeButton: some View {
    Button(action: onRemove) {
      Image(systemName: "xmark.circle.fill").font(.caption)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.secondary)
    .accessibilityLabel("Remove \(attachment.filename)")
  }
}
