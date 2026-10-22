import Charts
import EarTuneCore
import SwiftUI

/// Clinical-style audiogram: frequency across the top, 0 at the top = best hearing found, larger values lower.
/// Left ear is blue X, right ear is red O.
struct AudiogramChart: View {
    let audiogram: Audiogram

    private static let leftColor = Color.blue
    private static let rightColor = Color.red

    private struct Point: Identifiable {
        let id: String
        let label: String
        let value: Double
        let series: String
    }

    private var labels: [String] { audiogram.bands.map(TestBand.shortLabel) }

    private func points(_ ear: Ear) -> [Point] {
        let values = AudiogramAnalysis.dBAboveBest(audiogram)
        let column = ear == .left ? values.left : values.right
        let prefix = ear == .left ? "L" : "R"
        var segment = 0
        var out: [Point] = []
        for (i, v) in column.enumerated() {
            guard let v else { segment += 1; continue }   // a missing band breaks the line
            out.append(Point(id: "\(prefix)\(i)", label: labels[i], value: v, series: "\(prefix)\(segment)"))
        }
        return out
    }

    private var yMax: Double {
        let v = AudiogramAnalysis.dBAboveBest(audiogram)
        let worst = (v.left + v.right).compactMap { $0 }.max() ?? 0
        return max(20, (((worst + 4) / 10).rounded(.up)) * 10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            chart
                .frame(minHeight: 230)

            HStack(spacing: 18) {
                legendItem("Left ear", color: Self.leftColor) {
                    XMarkShape().stroke(Self.leftColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
                legendItem("Right ear", color: Self.rightColor) {
                    Circle().strokeBorder(Self.rightColor, lineWidth: 2)
                }
                Spacer()
                if let v = audiogram.systemVolume {
                    Text("Measured at \(Int((v * 100).rounded()))% volume")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(AudiogramAnalysis.summary(audiogram))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chart: some View {
        Chart {
            ForEach(points(.left)) { p in
                LineMark(x: .value("Frequency", p.label), y: .value("dB above best", p.value),
                         series: .value("Series", p.series))
                    .foregroundStyle(Self.leftColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                PointMark(x: .value("Frequency", p.label), y: .value("dB above best", p.value))
                    .symbol {
                        XMarkShape()
                            .stroke(Self.leftColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .frame(width: 10, height: 10)
                    }
            }
            ForEach(points(.right)) { p in
                LineMark(x: .value("Frequency", p.label), y: .value("dB above best", p.value),
                         series: .value("Series", p.series))
                    .foregroundStyle(Self.rightColor)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                PointMark(x: .value("Frequency", p.label), y: .value("dB above best", p.value))
                    .symbol {
                        Circle()
                            .strokeBorder(Self.rightColor, lineWidth: 2)
                            .frame(width: 11, height: 11)
                    }
            }
        }
        .chartXScale(domain: labels)
        // 0 at the top (best hearing), larger values lower down.
        .chartYScale(domain: .automatic(includesZero: true, reversed: true, dataType: Double.self) { domain in
            domain = [0, yMax]
        })
        .chartXAxis {
            AxisMarks(position: .top) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartXAxisLabel(position: .top, alignment: .center) {
            Text("Frequency (Hz)").font(.caption).foregroundStyle(.secondary)
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .stride(by: 10)) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartYAxisLabel(position: .leading, alignment: .center) {
            Text("dB above your best threshold").font(.caption).foregroundStyle(.secondary)
        }
        .chartLegend(.hidden)
    }

    private func legendItem<S: View>(_ title: String, color: Color, @ViewBuilder symbol: () -> S) -> some View {
        HStack(spacing: 6) {
            symbol().frame(width: 10, height: 10)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct XMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return p
    }
}
