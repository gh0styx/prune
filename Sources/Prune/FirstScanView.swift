import SwiftUI

struct FirstScanView: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let categories = store.junkCategories
        let pending = store.pending
        let finished = categories.filter { !pending.contains($0) }
        // A rescan retains the previous results until each job returns.
        let found = finished.reduce(Int64(0)) { $0 + store.size($1) }
        let active = !reduceMotion && phase == .active && !pending.isEmpty

        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 0) {
                    ScanPearl(active: active)
                    Text("Scanning your Mac")
                        .font(Theme.sans(27, .semibold)).tracking(-0.7)
                        .multilineTextAlignment(.center)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Found").foregroundStyle(Theme.muted)
                        Text(Fmt.bytes(found)).fontWeight(.semibold).monospacedDigit()
                    }
                    .font(Theme.sans(17))
                    .transaction { $0.animation = nil }
                    .padding(.top, 6)
                    ScanProgressLine(done: finished.count, total: categories.count, active: active)
                        .padding(.top, 22)
                    HStack {
                        Text(trf("%lld of %lld checked", finished.count, categories.count))
                            .monospacedDigit()
                        Spacer()
                        ScanClock(start: store.scanStarted)
                    }
                    .font(Theme.sans(12.5, .medium)).foregroundStyle(Theme.muted)
                    .padding(.top, 9)
                    ScanLocation().padding(.top, 14)
                }
                .frame(maxWidth: 520)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 251), spacing: 22)], spacing: 0) {
                    ForEach(Array(categories.enumerated()), id: \.element) { index, category in
                        let waiting = pending.contains(category)
                        ScanCategoryRow(category: category, pending: waiting,
                                        size: waiting ? 0 : store.size(category), active: active)
                            .appear(0.025 * Double(min(index, 8)))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .card(radius: 18)
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: 1040)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Keep the original mark intact. The reflection, lift and contact shadow share a clock.
private struct ScanPearl: View {
    let active: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !active)) { tick in
            let t = active ? tick.date.timeIntervalSinceReferenceDate : 0
            let lift = sin(t * 2 * .pi / 3.6)
            let light = (t / 3.6).truncatingRemainder(dividingBy: 1)
            ZStack {
                Ellipse()
                    .fill(RadialGradient(colors: [.black.opacity(scheme == .dark ? 0.5 : 0.2), .clear],
                                         center: .center, startRadius: 0, endRadius: 64))
                    .frame(width: 128, height: 128)
                    .scaleEffect(x: 1 - 0.15 * lift, y: 0.14)
                    .opacity(0.82 - 0.16 * lift)
                    .offset(y: 76)
                OrbView(size: 128, animated: active, glow: false)
                    .overlay {
                        if active {
                            LinearGradient(colors: [.clear, .white.opacity(scheme == .dark ? 0.46 : 0.18), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: 56, height: 220)
                                .rotationEffect(.degrees(28))
                                .offset(x: 300 * light - 150)
                                .frame(width: 128, height: 128)
                                .clipShape(BittenCircle(bite: 1))
                        }
                    }
                    .offset(y: -5 - 4 * lift)
            }
            .transaction { $0.animation = nil }
        }
        .frame(height: 192)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Only completed categories advance the fill. The moving glint indicates ongoing activity.
private struct ScanProgressLine: View {
    let done: Int
    let total: Int
    let active: Bool

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width * CGFloat(done) / CGFloat(max(1, total))
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.text.opacity(0.09))
                Capsule()
                    .fill(LinearGradient(colors: [Theme.blue, Theme.cyan], startPoint: .leading, endPoint: .trailing))
                    .frame(width: width)
                    .animation(active ? .smooth(duration: 0.38) : nil, value: done)
                if active {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                        let progress = (tick.date.timeIntervalSinceReferenceDate / 2.0).truncatingRemainder(dividingBy: 1)
                        LinearGradient(colors: [.clear, .white.opacity(0.36), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: 110)
                            .offset(x: (proxy.size.width + 110) * progress - 110)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

private struct ScanClock: View {
    let start: Date?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(start ?? context.date)))
            Label(String(format: "%d:%02d", seconds / 60, seconds % 60), systemImage: "stopwatch")
                .labelStyle(.titleAndIcon).monospacedDigit()
        }
    }
}

private struct ScanLocation: View {
    @Environment(Store.self) private var store
    var body: some View {
        let snapshot = store.scanLive
        VStack(spacing: 6) {
            Label {
                Text(verbatim: snapshot.path.isEmpty ? "—" : Fmt.tilde(snapshot.path))
                    .font(Theme.mono(11.5)).lineLimit(1).truncationMode(.middle)
                    .help(snapshot.path)
            } icon: {
                Image(systemName: "folder").font(.system(size: 12))
            }
            .labelStyle(.titleAndIcon)
            Text(trf("%@ folders looked at", snapshot.files.formatted(.number.locale(Lang.locale))))
                .font(Theme.sans(11.5)).monospacedDigit()
        }
        .foregroundStyle(Theme.muted)
        .transaction { $0.animation = nil }
    }
}

private struct ScanCategoryRow: View {
    let category: CategoryID
    let pending: Bool
    let size: Int64
    let active: Bool

    var body: some View {
        HStack(spacing: 9) {
            IconTile(symbol: category.tileSymbol, color: category.color, size: 28)
                .opacity(pending ? 0.65 : 1)
            Text(tr(category.title))
                .font(Theme.sans(12.5, .medium)).lineLimit(2)
                .foregroundStyle(pending ? Theme.muted : Theme.text)
            Spacer(minLength: 2)
            if pending {
                Image(systemName: "ellipsis")
                    .foregroundStyle(Theme.muted)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: active)
                    .accessibilityLabel(tr("Scanning"))
            } else {
                HStack(spacing: 7) {
                    Text(Fmt.bytes(size)).monospacedDigit().font(Theme.sans(12.5, .semibold))
                        .foregroundStyle(size > 0 ? Theme.text : Theme.faint)
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.green)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                .fixedSize()
                .transition(.opacity)
            }
        }
        .frame(minHeight: 46)
        .animation(active ? .snappy(duration: 0.25) : nil, value: pending)
    }
}
