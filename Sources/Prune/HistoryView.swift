import SwiftUI

/// Everything Prune removed, with undo and "free space now".
struct HistoryView: View {
    @Environment(Store.self) private var store

    var body: some View {
        let inTrash = store.history.reduce(0) { $0 + $1.inTrashSize }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader(title: "History",
                           subtitle: inTrash > 0 ? trf("%@ is still in the Trash. Free it or put things back.", Fmt.bytes(inTrash))
                                                 : "Everything Prune has removed.") {
                    EmptyView()
                }
                .appear()

                if store.history.isEmpty {
                    VStack(spacing: 10) {
                        ToolArtwork(symbol: "clock.arrow.circlepath", tint: Theme.blue)
                        Text("Nothing cleaned yet").font(Theme.sans(20, .semibold)).foregroundStyle(Theme.text)
                        Text("After you clean, it shows up here and you can undo it.")
                            .font(Theme.sans(13)).foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 100)
                    .appear()
                } else {
                    HistorySummary(entries: store.history).appear()
                    ForEach(Array(store.history.enumerated()), id: \.element.id) { i, entry in
                        HStack(alignment: .top, spacing: 14) {
                            VStack(spacing: 5) {
                                Circle().fill(entry.inTrashSize > 0 ? Theme.amber : Theme.muted).frame(width: 8, height: 8)
                                if i + 1 < store.history.count {
                                    Rectangle().fill(Theme.borderStrong).frame(width: 1).padding(.bottom, -24)
                                }
                            }.padding(.top, 26)
                            EntryCard(entry: entry)
                        }.appear(Double(min(i, 8)) * 0.04)
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .padding(.bottom, 32)
            .frame(maxWidth: 1000)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        // Items on a disk that comes back become available again; items on one that goes away are shown as such.
        .task { store.refreshHistory() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            store.refreshHistory()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            store.refreshHistory()
        }
    }
}

/// Totals across every cleaning: what is gone for good, what is still in the Trash, what was put back.
private struct HistorySummary: View {
    let entries: [HistoryEntry]

    var body: some View {
        HStack(spacing: 12) {
            stat("clock.arrow.circlepath", Theme.blue, tr("Cleanings"), "\(entries.count)")
            stat("internaldrive", Theme.teal, tr("Freed for good"), Fmt.bytes(sum([.deleted, .pruned])))
            stat("trash", Theme.amber, tr("In the Trash now"), Fmt.bytes(sum([.inTrash, .untracked])))
            stat("arrow.uturn.backward", Theme.green, tr("Put back"), Fmt.bytes(sum([.restored])))
        }
    }

    private func sum(_ states: [HistoryItem.State]) -> Int64 {
        entries.flatMap(\.items).filter { states.contains($0.state) }.reduce(0) { $0 + $1.size }
    }

    private func stat(_ symbol: String, _ tint: Color, _ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint).padding(.bottom, 5)
            Text(value).font(Theme.sans(20, .semibold)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.7).contentTransition(.numericText())
            Text(title).font(Theme.sans(12)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }
}

private struct EntryCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Store.self) private var store
    let entry: HistoryEntry
    @State private var open = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                IconTile(symbol: inTrashCount == 0 ? "checkmark" : "trash.fill",
                         color: inTrashCount == 0 ? Theme.green : Theme.amber, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plural(entry.items.count, .item) + " · " + Fmt.bytes(entry.total))
                        .font(Theme.sans(13.5, .semibold)).foregroundStyle(Theme.text)
                    Text(entry.date.formatted(date: .abbreviated, time: .shortened) + " · " + status)
                        .font(Theme.sans(12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                if !entry.restorable.isEmpty {
                    Button("Restore") { store.restore(entry) }
                        .buttonStyle(PruneButtonStyle(kind: .secondary, height: 30))
                }
                if !entry.deletable.isEmpty {
                    Button { store.requestPurge(entry) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "sparkles").font(.system(size: 11, weight: .bold))
                            Text(trf("Free %@", Fmt.bytes(entry.deletableSize)))
                        }
                    }
                    .buttonStyle(PruneButtonStyle(kind: .primary, height: 30))
                }
                Button { withAnimation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.08)) { open.toggle() } } label: {
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(open ? 180 : 0))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr(open ? "Hide details" : "Show details"))
            }
            .padding(14)

            if open {
                Hairline()
                VStack(spacing: 0) {
                    ForEach(entry.items) { item in
                        HStack(spacing: 10) {
                            Circle().fill(color(item)).frame(width: 6, height: 6)
                            Text(item.name).font(Theme.sans(12.5, .medium)).foregroundStyle(Theme.text).lineLimit(1)
                            Text(Fmt.tilde(item.originalPath)).font(Theme.mono(11)).foregroundStyle(Theme.faint)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(label(item)).font(Theme.sans(11)).foregroundStyle(Theme.muted)
                                .help(hint(item))
                            Text(Fmt.bytes(item.size)).font(Theme.mono(11.5)).foregroundStyle(Theme.muted)
                                .frame(width: 70, alignment: .trailing)
                            if item.canRestore {
                                Button("Put back") { store.restore(entry, only: item) }
                                    .buttonStyle(.ghost)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 32)
                    }
                }
                .padding(.vertical, 6)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -10)))
            }
        }
        .card()
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// Items that went to the Trash and are still there, including ones only Finder can put back.
    private var inTrashCount: Int { entry.items.filter { $0.state == .inTrash || $0.state == .untracked }.count }

    private var status: String {
        let trash = inTrashCount
        if trash == entry.items.count { return tr("in the Trash") }
        if trash == 0 { return tr("done") }
        return trf("%lld still in the Trash", trash)
    }

    private func label(_ item: HistoryItem) -> String {
        switch item.state {
        case .inTrash: item.volumeOffline ? tr("Disk not connected") : tr("In Trash")
        case .untracked: tr("In Trash · put back in Finder")
        case .restored: tr("Restored")
        case .deleted: tr("Deleted")
        case .pruned: tr("Removed for good")
        }
    }

    /// Why an item has no "Put back" or can't be freed from here.
    private func hint(_ item: HistoryItem) -> String {
        switch item.state {
        case .inTrash where item.volumeOffline:
            tr("The disk with this Trash is not connected. Connect it to put the item back.")
        case .inTrash where item.identity == nil:
            tr("Cleaned by an older Prune. Put it back here, or delete it from the Trash in Finder.")
        case .untracked:
            tr("Prune can't tell which item in the Trash this is. Put it back from the Trash in Finder.")
        case .pruned:
            tr("Removed by a command (Docker, Time Machine). It can't be put back.")
        default: ""
        }
    }

    private func color(_ item: HistoryItem) -> Color {
        switch item.state {
        case .inTrash: item.volumeOffline ? Theme.faint : Theme.amber
        case .untracked: Theme.amber
        case .restored: Theme.blue
        case .deleted, .pruned: Theme.green
        }
    }
}

/// Confirmation before permanently deleting what Prune put in the Trash.
struct PurgeSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let entry: HistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                IconTile(symbol: "exclamationmark.triangle.fill", color: Theme.red, size: 36)
                Text(trf("Delete %@ for good?", Fmt.bytes(entry.deletableSize)))
                    .font(Theme.sans(17, .semibold)).foregroundStyle(Theme.text)
            }
            Text(trf("This permanently deletes %@ Prune moved to the Trash. Nothing else in your Trash is touched. This can't be undone.", plural(entry.deletable.count, .item)))
                .font(Theme.sans(13)).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { store.confirmingPurge = nil }
                    .buttonStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                Button("Delete forever") { store.purge(entry) }
                    .buttonStyle(.danger)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(Theme.card)
    }
}
