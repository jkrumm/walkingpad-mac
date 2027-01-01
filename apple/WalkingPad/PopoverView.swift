import AppKit
import BasaltCore
import PadKit
import SwiftUI

/// The popover: the state, the current speed large, Start/Stop, the speed stepper and presets,
/// the walk in progress and today's totals.
struct PopoverView: View {
  let store: PadStore

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      PopoverHeader(store: store)
      if store.phase.hasPad {
        SpeedPanel(store: store)
        ControlPanel(store: store)
        RecordingWarning(store: store)
        if let session = store.status?.currentSession {
          TotalsSection(title: "This walk", totals: WalkTotals(session))
        }
      } else {
        if let reading = store.lastReading, let seenAt = store.lastSeenAt, store.lostWhileMoving {
          LastKnownSpeed(reading: reading, seenAt: seenAt)
        }
        if store.canStop {
          ControlPanel(store: store)
        } else {
          CommandError(store: store)
        }
        PhaseNotice(store: store)
        RecordingWarning(store: store)
      }
      if let status = store.status {
        TodaySection(totals: WalkTotals(today: status))
      }
      Divider()
      PopoverFooter()
    }
    .padding(16)
    .frame(width: 320, alignment: .leading)
    .onAppear { store.setPopoverOpen(true) }
    .onDisappear { store.setPopoverOpen(false) }
  }
}

private struct PopoverHeader: View {
  let store: PadStore

  var body: some View {
    // No status: the header's symbol shows the state, the recording warning has its own line.
    let content = MenuBarContent(phase: store.phase, status: nil, speed: 0)
    HStack(spacing: 10) {
      Image(systemName: content.symbol)
        .font(.title2)
        .foregroundStyle(store.phase.hasPad ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .frame(width: 28)
        .accessibilityHidden(true)  // the title beside it says the state
      VStack(alignment: .leading, spacing: 1) {
        Text(title).font(.headline)
        if let device = store.status?.device, store.phase.hasPad, !device.name.isEmpty {
          Text(device.name).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  /// The command in flight speaks for the belt until the host reports the new state.
  private var title: String {
    switch store.command {
    case .start: PadPhase.starting.title
    case .stop: PadPhase.stopping.title
    case .speed, nil: store.phase.title
    }
  }
}

/// The current speed, the stepper and the presets.
private struct SpeedPanel: View {
  let store: PadStore

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Text(PadFormat.speed(store.displayedSpeed))
          .font(.system(size: 52, weight: .semibold, design: .rounded))
          .foregroundStyle(store.phase.isMoving ? .primary : .tertiary)
          .monospacedDigit()
          .contentTransition(.numericText())
        Text("km/h").font(.title3).foregroundStyle(.secondary)
        Spacer()
        StepperButtons(store: store)
      }
      PresetRow(store: store)
    }
  }
}

private struct StepperButtons: View {
  let store: PadStore

  var body: some View {
    HStack(spacing: 6) {
      Button {
        Task { await store.changeSpeed(by: -1) }
      } label: {
        Image(systemName: "minus").frame(width: 18, height: 18)
      }
      .disabled(!store.canChangeSpeed || store.displayedSpeed <= SpeedRange.minimum)
      .help("Slower by \(PadFormat.speed(SpeedRange.step)) km/h")
      .accessibilityLabel("Slower")
      .accessibilityIdentifier("belt.slower")
      Button {
        Task { await store.changeSpeed(by: 1) }
      } label: {
        Image(systemName: "plus").frame(width: 18, height: 18)
      }
      .disabled(!store.canChangeSpeed || store.displayedSpeed >= SpeedRange.maximum)
      .help("Faster by \(PadFormat.speed(SpeedRange.step)) km/h")
      .accessibilityLabel("Faster")
      .accessibilityIdentifier("belt.faster")
    }
    .buttonStyle(.bordered)
    .buttonBorderShape(.circle)
    .controlSize(.large)
  }
}

/// Quick speeds: they set the speed while walking and start the belt at it when it stands.
private struct PresetRow: View {
  let store: PadStore

  var body: some View {
    HStack(spacing: 6) {
      ForEach(SpeedRange.presets, id: \.self) { speed in
        Button("\(PadFormat.speed(speed))") {
          Task {
            if store.phase == .active {
              await store.setSpeed(speed)
            } else {
              await store.start(speedKmh: speed)
            }
          }
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel(label(speed))
        // The identifier names the speed the same way in every locale.
        .accessibilityIdentifier("belt.preset.\(String(format: "%.1f", speed))")
      }
    }
    .buttonStyle(.bordered)
    .controlSize(.small)
    .disabled(!(store.canChangeSpeed || store.canStart))
  }

  /// What a press does now.
  private func label(_ speed: Double) -> String {
    let verb = store.phase == .active ? "Set speed to" : "Start at"
    return "\(verb) \(PadFormat.speed(speed)) km/h"
  }
}

/// Start, Stop, or the progress of the command in flight.
private struct ControlPanel: View {
  let store: PadStore

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      primaryButton
        .controlSize(.extraLarge)
        .frame(maxWidth: .infinity)
      CommandError(store: store)
    }
  }

  @ViewBuilder private var primaryButton: some View {
    if store.canStop {
      Button(role: .destructive) {
        Task { await store.stop() }
      } label: {
        Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .tint(Theme.Status.bad)
      .keyboardShortcut(.space, modifiers: [])
      .accessibilityIdentifier("belt.stop")
    } else if store.phase == .stopping {
      progress("Stopping")
    } else {
      Button {
        Task { await store.start() }
      } label: {
        Label("Start at \(PadFormat.speed(store.startSpeed)) km/h", systemImage: "play.fill")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(!store.canStart)
      .keyboardShortcut(.space, modifiers: [])
      .accessibilityIdentifier("belt.start")
    }
  }

  private func progress(_ text: String) -> some View {
    Button {
    } label: {
      HStack(spacing: 8) {
        ProgressView().controlSize(.small)
        Text(text)
      }
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.bordered)
    .disabled(true)
    .accessibilityIdentifier("belt.stopping")
  }
}

/// Why the last command failed.
private struct CommandError: View {
  let store: PadStore

  var body: some View {
    if let error = store.commandError {
      Label(error, systemImage: "exclamationmark.triangle.fill")
        .font(.caption)
        .foregroundStyle(Theme.Status.bad)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("belt.error")
    }
  }
}

/// The host cannot write the walk to its database.
private struct RecordingWarning: View {
  let store: PadStore

  var body: some View {
    if let warning = store.recordingWarning {
      Label(warning, systemImage: "exclamationmark.triangle.fill")
        .font(.callout)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

/// The speed the belt had when the pad or the host dropped out, and how old that is.
private struct LastKnownSpeed: View {
  let reading: BeltReading
  let seenAt: Date

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text("Last known: \(PadFormat.speed(reading.speedKmh)) km/h")
        .font(.title2.weight(.semibold))
        .monospacedDigit()
      Text("\(Text(seenAt, style: .relative)) ago")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }
}

/// No pad to control: what is wrong and the one action that helps.
private struct PhaseNotice: View {
  let store: PadStore

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let advice = store.phase.advice {
        Text(advice)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      switch store.phase {
      case .unconfigured, .unauthorized, .tokenUnreadable:
        SettingsButton(label: "Open Settings", systemImage: "gearshape")
          .buttonStyle(.borderedProminent)
      case .hostUnreachable, .padDisconnected:
        Button("Try Again") { Task { await store.refresh() } }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("belt.retry")
      default:
        ProgressView().controlSize(.small)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct PopoverFooter: View {
  var body: some View {
    HStack(spacing: 8) {
      HistoryButton()
      SettingsButton(label: "Settings", systemImage: "gearshape")
      Spacer()
      Button("Quit") { NSApplication.shared.terminate(nil) }
        .keyboardShortcut("q")
        .accessibilityIdentifier("settings.quit")
    }
    .buttonStyle(.bordered)
    .controlSize(.regular)
  }
}

/// Opens the Settings window and brings the accessory app forward, so the window is not left
/// behind the frontmost app.
struct SettingsButton: View {
  let label: String
  let systemImage: String
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button {
      openWindow(id: SettingsView.windowID)
      NSApplication.shared.activate()
    } label: {
      Label(label, systemImage: systemImage)
    }
    .accessibilityIdentifier("settings.open")
  }
}
