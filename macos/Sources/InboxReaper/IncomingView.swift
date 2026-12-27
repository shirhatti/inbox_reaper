import Charts
import ReaperCore
import SwiftUI

/// Emails arriving a day, and what's left of them after your decisions.
struct IncomingView: View {
    let service: ReviewService
    @State private var rate: IncomingRate?
    @State private var span = Span.quarter
    @State private var asTable = false
    @State private var pointed: Date?
    @Environment(\.colorScheme) private var scheme

    enum Span: String, CaseIterable, Identifiable {
        case quarter = "3 Months"
        case year = "1 Year"
        case all = "All"
        var id: String { rawValue }
        var days: Int { self == .quarter ? 91 : self == .year ? 365 : .max }
    }

    private static let arrived = "Arrived"
    private static let stayed = "Left after your deletes"
    private var colors: KeyValuePairs<String, Color> {
        scheme == .dark
            ? [Self.arrived: Color(red: 0.2, green: 0.549, blue: 0.929), Self.stayed: Color(red: 0.906, green: 0.4, blue: 0.141)]
            : [Self.arrived: Color(red: 0.145, green: 0.49, blue: 0.878), Self.stayed: Color(red: 0.957, green: 0.447, blue: 0.188)]
    }
    private func number(_ n: Double) -> String { n.formatted(.number.precision(.fractionLength(1))) }

    var body: some View {
        Group {
            if service.unscanned != 0 {
                ContentUnavailableView(
                    "Not scanned yet", systemImage: "chart.xyaxis.line",
                    description: Text("This appears once the whole INBOX has been scanned: the newest emails come last."))
            } else if let rate, !rate.days.isEmpty {
                content(rate, Array(rate.days.suffix(span.days)))
            } else if rate != nil {
                ContentUnavailableView("Not enough emails yet", systemImage: "chart.xyaxis.line")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Incoming")
        .task(id: service.incomingVersion) {
            // Deletes come in bursts: draw once they settle
            if rate != nil { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return }
            rate = await service.incomingRate()
        }
    }

    private func content(_ rate: IncomingRate, _ days: [IncomingRate.Day]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            tiles(rate)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Emails a day").font(.headline)
                    Text("Average of the last 7 days").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Show as", selection: $asTable) {
                    Image(systemName: "chart.xyaxis.line").accessibilityLabel("Chart").tag(false)
                    Image(systemName: "tablecells").accessibilityLabel("Table").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("Period", selection: $span) { ForEach(Span.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if asTable { table(days) } else { chart(rate, days) }
        }
        .padding(20)
    }

    // MARK: numbers

    private func tiles(_ rate: IncomingRate) -> some View {
        let month = rate.days.suffix(30)
        let n = Double(max(1, month.count))
        let arrived = Double(month.reduce(0) { $0 + $1.arrived }) / n
        let stayed = Double(month.reduce(0) { $0 + $1.stayed }) / n
        return HStack(alignment: .top, spacing: 36) {
            tile("Arrived a day", number(arrived), "Last 30 days")
            tile(
                "Left a day after your deletes", number(stayed),
                arrived > 0 ? "\((1 - stayed / arrived).formatted(.percent.precision(.fractionLength(0)))) removed" : "")
            if let before = rate.before {
                if let since = rate.since {
                    tile("Arriving since unsubscribing", number(since), "\(number(before)) in the 30 days before")
                } else if let began = rate.began {
                    tile(
                        "Arriving since unsubscribing", "–",
                        "\(number(before)) before. Compares from \(Calendar.current.date(byAdding: .day, value: 8, to: began)!.formatted(.dateTime.month().day()))")
                }
            }
        }
    }

    private func tile(_ title: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size: 30, weight: .semibold))
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: chart

    private func chart(_ rate: IncomingRate, _ days: [IncomingRate.Day]) -> some View {
        let first = days[0].date
        let last = days[days.count - 1].date
        let shown = pointed.flatMap { p in days.min { abs($0.date.timeIntervalSince(p)) < abs($1.date.timeIntervalSince(p)) } }
        return Chart {
            ForEach(days) { d in
                LineMark(x: .value("Day", d.date), y: .value("Emails a day", d.arrivedAverage), series: .value("Line", Self.arrived))
                    .foregroundStyle(by: .value("Line", Self.arrived))
            }
            ForEach(days) { d in
                LineMark(x: .value("Day", d.date), y: .value("Emails a day", d.stayedAverage), series: .value("Line", Self.stayed))
                    .foregroundStyle(by: .value("Line", Self.stayed))
            }
            if let began = rate.began, began >= first {
                RuleMark(x: .value("Day", began)).lineStyle(.init(lineWidth: 1)).foregroundStyle(.secondary)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text("Unsubscribing began").font(.caption).foregroundStyle(.secondary)
                    }
                if let before = rate.before {
                    trend("Before", before, Calendar.current.date(byAdding: .day, value: -30, to: began)!, began)
                }
                if let since = rate.since { trend("Since", since, began, last) }
            }
            if let shown {
                RuleMark(x: .value("Day", shown.date)).lineStyle(.init(lineWidth: 1)).foregroundStyle(.tertiary)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) { tooltip(shown) }
                PointMark(x: .value("Day", shown.date), y: .value("Emails a day", shown.arrivedAverage))
                    .foregroundStyle(by: .value("Line", Self.arrived))
                PointMark(x: .value("Day", shown.date), y: .value("Emails a day", shown.stayedAverage))
                    .foregroundStyle(by: .value("Line", Self.stayed))
            }
        }
        .chartForegroundStyleScale(colors)
        .chartLegend(position: .top, alignment: .leading)
        .chartXScale(domain: first...max(last, rate.began.map { $0 >= first ? $0 : last } ?? last))
        .chartXSelection(value: $pointed)
        .chartYAxis {
            AxisMarks { _ in
                AxisGridLine(stroke: .init(lineWidth: 0.5))
                AxisValueLabel()
            }
        }
        .accessibilityLabel("Emails a day, average of the last 7 days")
    }

    /// The mean of what arrived over a stretch, as a dashed line.
    private func trend(_ name: String, _ value: Double, _ from: Date, _ to: Date) -> some ChartContent {
        ForEach([from, to], id: \.self) { x in
            LineMark(x: .value("Day", x), y: .value("Emails a day", value), series: .value("Line", name))
                .lineStyle(.init(lineWidth: 1.5, dash: [5, 4]))
                .foregroundStyle(.primary)
        }
    }

    private func tooltip(_ d: IncomingRate.Day) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(d.date, format: .dateTime.weekday().month().day().year()).font(.caption).foregroundStyle(.secondary)
            ForEach([(Self.arrived, d.arrivedAverage), (Self.stayed, d.stayedAverage)], id: \.0) { name, value in
                HStack(spacing: 6) {
                    Capsule().fill(colors.first { $0.key == name }!.value).frame(width: 12, height: 2)
                    Text(number(value)).fontWeight(.semibold).monospacedDigit()
                    Text(name).foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .padding(8)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(.quaternary) }
    }

    private func table(_ days: [IncomingRate.Day]) -> some View {
        Table(Array(days.reversed())) {
            TableColumn("Day") { Text($0.date, format: .dateTime.year().month().day()) }
            TableColumn("Arrived") { Text($0.arrived.formatted()).monospacedDigit() }
            TableColumn("Left") { Text($0.stayed.formatted()).monospacedDigit() }
            TableColumn("Arrived, 7-day average") { Text(number($0.arrivedAverage)).monospacedDigit() }
            TableColumn("Left, 7-day average") { Text(number($0.stayedAverage)).monospacedDigit() }
        }
    }
}
