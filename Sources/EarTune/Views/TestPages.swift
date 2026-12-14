import EarTuneCore
import SwiftUI

/// Wraps HearingTestView: shows the last result and starts a new test.
struct HearingTestPage: View {
    @EnvironmentObject private var model: AppModel
    @State private var running = false
    @State private var runID = UUID()

    var body: some View {
        Group {
            if let device = model.targetDevice {
                if running {
                    HearingTestView(deviceID: device.id, deviceName: device.name, mode: model.effectiveMode,
                                    onActiveChange: model.setTestActive) { audiogram in
                        model.saveAudiogram(audiogram)
                        running = false
                    }
                    .id(runID)
                    .overlay(alignment: .topTrailing) {
                        Button("Cancel") {
                            running = false
                            model.setTestActive(false)
                        }
                        .padding()
                    }
                } else {
                    summary
                }
            } else {
                NoDeviceView()
            }
        }
        .navigationTitle("Hearing Test")
        .onDisappear { if running { model.setTestActive(false) } }
    }

    private var summary: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Find the quietest sound each ear can hear at each pitch. Hold Space while you hear the beeps and let go when you can't. Each ear is tested alone.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let audiogram = model.profile.audiogram {
                    GroupBox {
                        AudiogramChart(audiogram: audiogram)
                            .padding(6)
                    }
                    Text("These uncalibrated tones are an optional starting point for setting the EQ. The results have no diagnostic meaning.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(model.profile.audiogram == nil ? "Start hearing test" : "Retake hearing test") {
                    runID = UUID()
                    running = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
    }
}

/// Wraps CenteringView: picks which listening mode the result is saved for.
struct CenteringPage: View {
    @EnvironmentObject private var model: AppModel
    @State private var running = false
    @State private var runID = UUID()
    @State private var slot: ListeningMode?
    @State private var slotChosen = false
    @State private var justSaved: String?

    var body: some View {
        Group {
            if let device = model.targetDevice {
                if running {
                    CenteringView(bands: model.profile.bands, initialBalance: model.initialBalance(for: slot),
                                  deviceID: device.id, deviceName: device.name, mode: slot,
                                  onActiveChange: model.setTestActive) { balance in
                        model.saveCentering(balance, for: slot)
                        justSaved = slot?.label ?? "Default"
                        running = false
                    }
                    .id(runID)
                    .overlay(alignment: .topTrailing) {
                        Button("Cancel") {
                            running = false
                            model.setTestActive(false)
                        }
                        .padding()
                    }
                } else {
                    setup
                }
            } else {
                NoDeviceView()
            }
        }
        .navigationTitle("Center the Sound")
        .onAppear {
            if !slotChosen { slot = model.effectiveMode }
        }
        .onChange(of: model.effectiveMode) { _, mode in
            if !slotChosen && !running { slot = mode }
        }
        .onDisappear { if running { model.setTestActive(false) } }
    }

    private var setup: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("For each pitch, from deep bass to treble, you'll hear the same sound in both ears. Slide until it sits right in the middle of your head. That gives each pitch its own balance, so the bass and the melody both end up centred.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let justSaved {
                    Label("Saved for \(justSaved).", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    if !model.settings.enabled {
                        Button("Turn on EarTune") { model.settings.enabled = true }
                            .buttonStyle(.borderedProminent)
                    }
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Save result for", selection: Binding(
                            get: { slot },
                            set: { slot = $0; slotChosen = true }
                        )) {
                            Text("Default (all modes)").tag(ListeningMode?.none)
                            ForEach(ListeningMode.allCases) { mode in
                                Text(mode.label + (model.profile.hasMeasurement(for: mode) ? "  ✓" : ""))
                                    .tag(ListeningMode?.some(mode))
                            }
                        }
                        .frame(maxWidth: 360)
                        Text(slotHint)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button(slotMeasured ? "Measure again" : "Start") {
                    model.chooseMode(slot)
                    runID = UUID()
                    justSaved = nil
                    running = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
    }

    private var slotMeasured: Bool {
        slot.map { model.profile.hasMeasurement(for: $0) } ?? model.profile.balanceDB.contains { $0 != 0 }
    }

    private var slotHint: String {
        if let slot {
            return "Set your headphones to \(slot.label) manually. This saves a balance preset for that mode."
        }
        return "Used for any mode you haven't measured separately."
    }
}

struct NoDeviceView: View {
    var body: some View {
        ContentUnavailableView("Connect your earphones",
                               systemImage: "headphones",
                               description: Text("Pick your earphones on the Overview page. Tests play through them."))
    }
}
