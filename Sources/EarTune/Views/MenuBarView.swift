import EarTuneCore
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "ear.fill").foregroundStyle(.tint)
                Text("EarTune").font(.headline)
                Spacer()
                Toggle("", isOn: $model.settings.enabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            StatusPill(status: model.status)

            VStack(alignment: .leading, spacing: 4) {
                Text("Balance preset").font(.caption).foregroundStyle(.secondary)
                ModePicker()
                    .controlSize(.small)
            }
            Text(model.balanceSourceDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            CompareButton(title: "Hold to hear without correction", systemImage: "ear.badge.waveform",
                       isPressed: $model.comparingOriginal)
                .disabled(!model.status.isActive)
                .opacity(model.status.isActive ? 1 : 0.5)

            Divider()

            HStack {
                Button("Open EarTune…") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 290)
    }
}
