import SwiftUI

struct HeroCard: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var highlighted: CategoryID?

    @State private var outerFocus: Bool?

    var body: some View {
        let ranked = store.junkCategories.map { ($0, store.size($0)) }.sorted { $0.1 > $1.1 }
        let categories = ranked.map { $0.0 }
        VStack(spacing: 18) {
            HStack(spacing: 20) {
                VStack(spacing: 12) {
                    SpaceBreakdown(values: ranked, highlighted: $highlighted, outerFocus: outerFocus)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 318)
                    VStack(spacing: 6) {
                        key(outer: false, label: "Reclaimable space", size: store.reclaimable)
                        key(outer: true, label: "Selected", size: store.selectedSize)
                    }
                    .frame(maxWidth: 288)
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 2) {
                    ForEach(categories.prefix(6)) { category in
                        row(category)
                    }
                }
                .frame(minWidth: 285, maxWidth: .infinity)
            }
            Hairline()
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 275), spacing: 18)], spacing: 4) {
                ForEach(categories.dropFirst(6)) { category in
                    row(category)
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: highlighted)
    }

    private func key(outer: Bool, label: String, size: Int64) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().stroke(outer ? Theme.blue : Theme.borderStrong, lineWidth: 2)
                Circle().stroke(outer ? Theme.borderStrong : Theme.blue, lineWidth: 3).padding(4)
            }
            .frame(width: 17, height: 17)
            .accessibilityHidden(true)
            Text(tr(label)).foregroundStyle(Theme.muted)
            Spacer(minLength: 0)
            Text(Fmt.bytes(size)).monospacedDigit().fontWeight(.semibold)
                .contentTransition(.numericText(value: Double(size)))
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: size)
        }
        .font(Theme.sans(12))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { outerFocus = outer }
            else if outerFocus == outer { outerFocus = nil }
        }
        .help(tr(outer ? "Outer ring shows the selected size in each category." : "Inner ring shows the space you can reclaim in each category."))
    }

    private func row(_ category: CategoryID) -> some View {
        CategoryCard(category: category, highlighted: highlighted == category)
            .onHover { inside in
                if inside { highlighted = category }
                else if highlighted == category { highlighted = nil }
            }
    }
}

private struct SpaceBreakdown: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let values: [(CategoryID, Int64)]
    @Binding var highlighted: CategoryID?
    let outerFocus: Bool?
    @State private var entered = false

    private struct Slice: Identifiable {
        let id: CategoryID
        let start: Double
        let end: Double
    }

    private var slices: [Slice] {
        let total = values.reduce(0.0) { $0 + Double($1.1) }
        var start = 0.0
        return values.compactMap { category, bytes in
            guard bytes > 0 else { return nil }
            let end = start + Double(bytes) / total
            defer { start = end }
            return Slice(id: category, start: start, end: min(1, end))
        }
    }

    var body: some View {
        let segments = slices
        let active = segments.first { $0.id == highlighted }?.id
        let bytes = outerFocus == true ? store.selectedSize : (active.map { store.size($0) } ?? store.reclaimable)
        let parts = Fmt.parts(bytes)
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle().stroke(Theme.text.opacity(0.055), lineWidth: side * 0.16)
                    .padding(side * 0.16)
                ForEach(segments) { segment in
                    band(segment, side: side)
                        .opacity(active == nil || segment.id == active ? 1 : 0.43)
                        .scaleEffect(active == segment.id ? 1.045 : 1)
                }
                VStack(spacing: 4) {
                    Text(parts.value)
                        .font(Theme.sans(side * 0.135, .semibold))
                        .tracking(-1.5)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(parts.unit).font(Theme.sans(15, .medium)).foregroundStyle(Theme.muted)
                }
                .minimumScaleFactor(0.65)
                .frame(width: side * 0.42)
                .foregroundStyle(active?.color ?? Theme.text)
                .lineLimit(1)
                .allowsHitTesting(false)
            }
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let category = hit(point, side: side, segments: segments)
                    if category != highlighted { highlighted = category }
                case .ended: highlighted = nil
                }
            }
            .onTapGesture { point in
                if let category = hit(point, side: side, segments: segments) {
                    store.route = .category(category)
                }
            }
            .accessibilityElement(children: .combine)
            .onAppear {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.65)) { entered = true }
            }
        }
    }

    // Inner band shows category size. The outer rail marks the selected share of each category.
    private func band(_ segment: Slice, side: CGFloat) -> some View {
        let gap = min(0.0018, (segment.end - segment.start) * 0.12)
        let start = segment.start + gap
        let end = segment.end - gap
        let selected = store.selected(in: segment.id).reduce(Int64(0)) { $0 + $1.size }
        let share = Double(selected) / Double(max(1, store.size(segment.id)))
        let tint = segment.id.color
        return ZStack {
            Circle().trim(from: start, to: entered || reduceMotion ? end : start)
                .stroke(tint.gradient, lineWidth: side * 0.16)
                .padding(side * 0.16)
                .opacity(outerFocus == true ? 0.22 : 1)
            Circle().trim(from: start, to: end)
                .stroke(tint.opacity(outerFocus == false ? 0.06 : 0.18), lineWidth: side * 0.033)
                .padding(side * 0.045)
            Circle().trim(from: start, to: start + (end - start) * (entered || reduceMotion ? share : 0))
                .stroke(tint.opacity(outerFocus == false ? 0.2 : 1), lineWidth: side * 0.033)
                .padding(side * 0.045)
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: share)
                .animation(reduceMotion ? nil : .smooth(duration: 0.48).delay(0.24), value: entered)
        }
        .rotationEffect(.degrees(-90))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: outerFocus)
    }

    private func hit(_ point: CGPoint, side: CGFloat, segments: [Slice]) -> CategoryID? {
        let x = point.x / side - 0.5
        let y = point.y / side - 0.5
        guard (0.26...0.495).contains(hypot(x, y)) else { return nil }
        let turn = (atan2(x, -y) / (2 * .pi) + 1).truncatingRemainder(dividingBy: 1)
        return segments.first { turn >= $0.start && turn < $0.end }?.id
    }
}
