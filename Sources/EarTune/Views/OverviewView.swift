import EarTuneCore
import SwiftUI

struct OverviewView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var page: Page

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                setupSteps
                if model.hasAnyMeasurement {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("What each ear gets").font(.headline)
                            EarCurvesChart(profile: model.profile, mode: model.effectiveMode)
                                .frame(height: 200)
                        }
                        .padding(6)
                    }
                }
                settingsBox
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .navigationTitle("Overview")
    }

    private var header: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: model.status.isActive ? "ear.fill" : "ear")
                        .font(.system(size: 34))
                        .foregroundStyle(model.status.isActive ? Color.green : Color.secondary)
                        .frame(width: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Balance my audio").font(.title2.weight(.semibold))
                        Text(model.status.detail)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: $model.settings.enabled)
                        .toggleStyle(.switch)
                        .controlSize(.large)
                        .labelsHidden()
                }

                Divider()

                HStack(spacing: 16) {
                    Picker("Earphones", selection: Binding(
                        get: { model.settings.targetDeviceUID ?? "" },
                        set: { uid in if let d = model.devices.first(where: { $0.uid == uid }) { model.selectDevice(d) } }
                    )) {
                        if model.targetDevice == nil {
                            Text(model.settings.targetDeviceName.map { "\($0) (not connected)" } ?? "Choose…").tag(model.settings.targetDeviceUID ?? "")
                        }
                        ForEach(model.devices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .frame(maxWidth: 340)
                    Spacer()
                    CompareButton(title: "Hold to compare", systemImage: "ear.badge.waveform",
                               isPressed: $model.comparingOriginal)
                        .disabled(!model.status.isActive)
                        .opacity(model.status.isActive ? 1 : 0.5)
                        .help("While held, the correction is removed so you can hear the difference.")
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Image(systemName: "headphones")
                        Text("Balance preset")
                        ModePicker()
                            .frame(maxWidth: 430)
                    }
                    Text(model.balanceSourceDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if model.status.isActive {
                    LevelReadout(processor: model.processor)
                }
            }
            .padding(8)
        }
    }

    private var setupSteps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set up").font(.headline)
            StepRow(number: 1, title: "Hearing test",
                    detail: model.profile.audiogram.map { "Done \($0.date.formatted(date: .abbreviated, time: .omitted)). Shows the relative test tone levels you marked." }
                        ?? "Optional, ~6 min. Mark the quietest tones you notice to initialize the sliders.",
                    done: model.profile.audiogram != nil,
                    action: "Open") { page = .hearingTest }
            StepRow(number: 2, title: "Center the sound",
                    detail: centeringDetail,
                    done: model.hasAnyMeasurement,
                    action: "Open") { page = .centering }
            StepRow(number: 3, title: "Fine-tune (optional)",
                    detail: "Nudge any band by ear while music plays.",
                    done: false,
                    action: "Open") { page = .fineTune }
        }
    }

    private var centeringDetail: String {
        let measured = ListeningMode.allCases.filter { model.profile.hasMeasurement(for: $0) }.map(\.label)
        if !measured.isEmpty { return "Measured for: \(measured.joined(separator: ", ")). ~3 min per mode." }
        if model.hasAnyMeasurement { return "Default balance saved. You can save a separate balance for each listening mode." }
        return "~3 min. For each pitch, slide until the sound sits in the middle of your head."
    }

    private var settingsBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Open at login", isOn: $model.launchAtLogin)
                Text("Choose the matching balance preset here after changing modes on your headphones. EarTune never controls the headphones. If audio is silent, turn off processing and check System Audio Recording in System Settings → Privacy & Security.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct StepRow: View {
    let number: Int
    let title: String
    let detail: String
    let done: Bool
    let action: String
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done ? Color.green.opacity(0.2) : Color.secondary.opacity(0.15))
                if done {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.green)
                } else {
                    Text("\(number)").font(.caption.bold())
                }
            }
            .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(action, action: perform)
        }
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Live peak levels from the processor, so it's visible that audio is flowing through.
struct LevelReadout: View {
    let processor: StereoEQProcessor

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.15)) { _ in
            let meters = processor.meters
            HStack(spacing: 14) {
                Image(systemName: "waveform").foregroundStyle(.green)
                Text("In \(Self.format(meters.inputPeakDB))")
                Text("Out \(Self.format(meters.outputPeakDB))")
                if meters.limiterReductionDB > 0.1 {
                    Text(String(format: "Limiter −%.1f dB", meters.limiterReductionDB)).foregroundStyle(.orange)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private static func format(_ db: Float) -> String {
        db <= -119 ? "silent" : String(format: "%.0f dB", db)
    }
}

/// Select a saved balance independently of headphone controls.
struct ModePicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Picker("Balance preset", selection: Binding(get: { model.settings.manualMode },
                                                  set: { model.chooseMode($0) })) {
            Text("Default").tag(ListeningMode?.none)
            ForEach(ListeningMode.allCases) { mode in
                Text(mode.shortLabel).tag(ListeningMode?.some(mode))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
    }
}
