import EarTuneCore
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case overview, hearingTest, centering, fineTune

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .hearingTest: "Hearing Test"
        case .centering: "Center the Sound"
        case .fineTune: "Fine-Tune"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "ear"
        case .hearingTest: "waveform.path.ecg"
        case .centering: "dot.circle.and.hand.point.up.left.fill"
        case .fineTune: "slider.horizontal.3"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var page: Page = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(Page.allCases) { page in
                    Label(page.title, systemImage: page.symbol).tag(page)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .bottom) {
                StatusPill(status: model.status)
                    .padding(12)
            }
        } detail: {
            switch page {
            case .overview: OverviewView(page: $page)
            case .hearingTest: HearingTestPage()
            case .centering: CenteringPage()
            case .fineTune: FineTuneView()
            }
        }
        .frame(minWidth: 860, minHeight: 620)
    }
}

struct StatusPill: View {
    let status: RouterStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(status.color).frame(width: 8, height: 8)
            Text(status.title)
                .font(.caption)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }
}

/// A button that's "on" only while held down. Used for A/B comparison.
struct CompareButton: View {
    let title: String
    let systemImage: String
    @Binding var isPressed: Bool

    var body: some View {
        Label(title, systemImage: systemImage)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isPressed ? Color.accentColor.opacity(0.3) : Color.secondary.opacity(0.12))
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !isPressed { isPressed = true } }
                    .onEnded { _ in isPressed = false }
            )
            .accessibilityAddTraits(.isButton)
    }
}
