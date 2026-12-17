import SwiftUI

struct OverviewView: View {
    @Environment(Store.self) private var store

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var subtitle: String {
        if store.isScanning { return "Scanning your Mac…" }
        if let last = store.lastScan { return trf("Last scanned %@", Fmt.relative(last)) + " · " + trf("%@ found", plural(store.allItems.count, .item)) }
        return "Find gigabytes hiding in dependencies, build output and caches."
    }

    var body: some View {
        ZStack {
            if !store.isScanning && !store.hasScanned {
                ReadyView().transition(.opacity)
            } else if store.isScanning {
                FirstScanView().transition(.opacity)
            } else {
                dashboard.transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.36), value: store.lastScan == nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.36), value: store.isScanning)
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageHeader(title: "Overview", subtitle: subtitle) {
                    Button { store.scan() } label: {
                        Label("Scan", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.secondary)
                    .disabled(store.isScanning)
                }
                .appear()

                HeroCard()
                    .appear(0.04)

                Group {
                    if store.developerMode {
                        let projects = store.staleProjects
                        if !projects.isEmpty {
                            TopItemsCard(
                                title: "Stale projects",
                                subtitle: trf("No commits in %lld+ days. Their dependencies are safe to drop.", Prefs.staleDays),
                                items: Array(projects.prefix(6)),
                                empty: store.isScanning ? "Looking through your projects…" : "Every project is active. Nice.",
                                route: .category(.nodeModules),
                                detail: { $0.reason })
                        }
                    } else {
                        TopItemsCard(
                            title: "Largest files",
                            subtitle: "The biggest single files in your home folder.",
                            items: Array(store.items(.largeFiles).prefix(6)),
                            empty: store.isMappingDisk ? tr("Mapping your disk…") : trf("No files over %lld MB.", Prefs.largeFileMB),
                            route: .category(.largeFiles),
                            detail: { trf("modified %@", Fmt.relative($0.lastActivity)) },
                            selectable: false)
                    }
                }
                .appear(0.4)
            }
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .padding(.bottom, 40)
            .frame(maxWidth: 1180)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Selected").foregroundStyle(Theme.muted)
                        Text(Fmt.bytes(store.selectedSize)).fontWeight(.semibold)
                            .monospacedDigit().contentTransition(.numericText(value: Double(store.selectedSize)))
                            .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: store.selectedSize)
                    }
                    Text(plural(store.selectedItems.count, .item))
                        .font(Theme.sans(11.5)).foregroundStyle(Theme.muted)
                }
                .fixedSize()
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Text("Free on disk").foregroundStyle(Theme.muted)
                        Text(Fmt.bytes(store.disk.free)).monospacedDigit()
                    }.fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                CleanButton(items: store.selectedItems)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 15)
            .background(Theme.card)
            .overlay(alignment: .top) { Hairline() }
        }
    }
}
