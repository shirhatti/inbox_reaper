import ReaperCore
import SwiftUI

extension ReviewItem {
    /// The boxes this email passes through in the flow chart.
    var path: [String] {
        row.isDelete
            ? ["all", "op:delete", "d:\(reason)", "t:\(tier.rawValue)", "c:\(category)"]
            : ["all", "op:keep", "k:\(reason)"]
    }
}

/// Page → keep or delete → reason → risk → category. Click a box to review it.
struct FlowChart: View {
    let items: [ReviewItem]
    let marks: [String: Mark]
    let showKept: Bool
    @Binding var selected: String

    struct Node: Identifiable {
        var id: String
        var column: Int
        var count = 0
        var marked = 0
        var spared = 0
        var rect = CGRect.zero
        var title: String {
            switch id {
            case "all": "This page"
            case "op:delete": "Delete"
            case "op:keep": "Keep"
            default:
                id.hasPrefix("t:") ? "\(id.dropFirst(2)) risk" : String(id.dropFirst(2)).prefix(1).uppercased() + id.dropFirst(3)
            }
        }
        var color: Color {
            if id == "all" || id == "op:keep" || id.hasPrefix("k:") { return .gray }
            if id.hasPrefix("t:") { return Tier(rawValue: String(id.dropFirst(2)))!.color }
            return id.hasPrefix("c:") ? .indigo : .accentColor
        }
        var rank: Int {
            if id.hasPrefix("t:") { return Tier.allCases.firstIndex { "t:" + $0.rawValue == id }! - 1_000_000 }
            return (id.hasPrefix("k:") || id == "op:keep" ? 0 : -500_000) - count
        }
    }

    struct Band {
        var from: CGRect
        var to: CGRect
        var color: Color
    }

    private static let bar: CGFloat = 12
    private static let gap: CGFloat = 8

    private func layout(_ size: CGSize) -> ([Node], [Band]) {
        var nodes: [String: Node] = [:]
        var links: [[String]: Int] = [:]
        for i in items where showKept || i.row.isDelete {
            let path = i.path
            let mark = marks[i.id]
            for (c, id) in path.enumerated() {
                nodes[id, default: Node(id: id, column: c)].count += 1
                if mark == .delete { nodes[id]!.marked += 1 }
                if mark == .keep { nodes[id]!.spared += 1 }
                if c > 0 { links[[path[c - 1], id], default: 0] += 1 }
            }
        }
        let total = nodes["all"]?.count ?? 0
        guard total > 0 else { return ([], []) }
        let columns = (0..<5).map { c in nodes.values.filter { $0.column == c }.sorted { ($0.rank, $0.id) < ($1.rank, $1.id) } }
        let most = columns.map(\.count).max()!
        let scale = max(0.01, (size.height - Self.gap * CGFloat(most - 1)) / CGFloat(total))
        let step = (size.width - 150) / 4
        for column in columns {
            var y: CGFloat = 0
            for n in column {
                let h = max(2, CGFloat(n.count) * scale)
                nodes[n.id]!.rect = CGRect(x: CGFloat(n.column) * step, y: y, width: Self.bar, height: h)
                y += max(h, 13) + Self.gap  // room for the label of a thin box
            }
        }
        // Too many thin boxes: squeeze so the chart still fits
        for column in columns {
            guard let bottom = column.last.map({ nodes[$0.id]!.rect.maxY }), bottom > size.height else { continue }
            for n in column {
                nodes[n.id]!.rect.origin.y *= size.height / bottom
                nodes[n.id]!.rect.size.height *= size.height / bottom
            }
        }
        var out: [String: CGFloat] = [:]
        var into: [String: CGFloat] = [:]
        let bands = links.sorted {
            let (a, b) = (nodes[$0.key[0]]!.rect.minY, nodes[$1.key[0]]!.rect.minY)
            return a != b ? a < b : nodes[$0.key[1]]!.rect.minY < nodes[$1.key[1]]!.rect.minY
        }.map { link, n in
            let (a, b) = (nodes[link[0]]!, nodes[link[1]]!)
            let (ha, hb) = (a.rect.height * CGFloat(n) / CGFloat(a.count), b.rect.height * CGFloat(n) / CGFloat(b.count))
            defer {
                out[a.id, default: 0] += ha
                into[b.id, default: 0] += hb
            }
            return Band(
                from: CGRect(x: a.rect.maxX, y: a.rect.minY + out[a.id, default: 0], width: 0, height: ha),
                to: CGRect(x: b.rect.minX, y: b.rect.minY + into[b.id, default: 0], width: 0, height: hb),
                color: b.id.hasPrefix("c:") ? a.color : b.color)
        }
        return (nodes.values.sorted { $0.id < $1.id }, bands)
    }

    var body: some View {
        GeometryReader { geo in
            let (nodes, bands) = layout(geo.size)
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    for b in bands {
                        let mid = (b.from.minX + b.to.minX) / 2
                        var p = Path()
                        p.move(to: b.from.origin)
                        p.addCurve(
                            to: b.to.origin, control1: CGPoint(x: mid, y: b.from.minY), control2: CGPoint(x: mid, y: b.to.minY))
                        p.addLine(to: CGPoint(x: b.to.minX, y: b.to.maxY))
                        p.addCurve(
                            to: CGPoint(x: b.from.minX, y: b.from.maxY), control1: CGPoint(x: mid, y: b.to.maxY),
                            control2: CGPoint(x: mid, y: b.from.maxY))
                        ctx.fill(p, with: .color(b.color.opacity(0.18)))
                    }
                }
                ForEach(nodes) { n in box(n) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Flow of emails by decision, reason, risk and category")
    }

    private func title(_ n: Node) -> String { n.id == "all" && !showKept ? "Suggested" : n.title }

    private func box(_ n: Node) -> some View {
        Button { selected = n.id } label: {
            HStack(spacing: 5) {
                ZStack(alignment: .bottom) {
                    Rectangle().fill(n.color.opacity(0.85))
                    // Share already marked: delete from the bottom, then don't delete
                    if !n.id.hasPrefix("k:"), n.id != "op:keep", n.id != "all" {
                        VStack(spacing: 0) {
                            Rectangle().fill(.blue).frame(height: n.rect.height * CGFloat(n.spared) / CGFloat(n.count))
                            Rectangle().fill(.primary).frame(height: n.rect.height * CGFloat(n.marked) / CGFloat(n.count))
                        }
                        .frame(width: 4)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .frame(width: Self.bar, height: n.rect.height)
                .clipShape(.rect(cornerRadius: 2))
                Text("\(title(n)) \(n.count.formatted())")
                    .font(.caption)
                    .fontWeight(selected == n.id ? .bold : .regular)
                    .monospacedDigit()
                    .padding(.horizontal, 3)
                    .background(selected == n.id ? Color.accentColor.opacity(0.2) : .clear, in: .rect(cornerRadius: 3))
                    .fixedSize()
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("\(title(n)): \(n.count) emails, \(n.marked) to delete, \(n.spared) not to delete")
        // Leading edge on the box, centred on its height
        .alignmentGuide(.leading) { _ in -n.rect.minX }
        .alignmentGuide(.top) { d in d.height / 2 - n.rect.midY }
    }
}
