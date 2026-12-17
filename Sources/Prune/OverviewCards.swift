import SwiftUI

// MARK: Category card

struct CategoryCard: View {
    @Environment(Store.self) private var store
    let category: CategoryID
    let highlighted: Bool

    var body: some View {
        let items = store.items(category)
        let eligible = items.filter { !$0.reportOnly && !$0.checkFirst }
        let count = eligible.filter { store.selection.contains($0.id) }.count
        let state: Bool? = count == 0 ? false : count == eligible.count ? true : nil
        let size = store.size(category)
        let info = store.reportOnlySize(category)
        HStack(spacing: 6) {
            Button {
                store.route = .category(category)
            } label: {
                HStack(spacing: 10) {
                    IconTile(symbol: category.tileSymbol, color: category.color, size: 32)
                        .scaleEffect(highlighted ? 1.08 : 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tr(category.title))
                            .font(Theme.sans(13, .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        detail(size: size, info: info, count: items.count)
                            .font(Theme.sans(11))
                            .foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 0)
                    Text(Fmt.bytes(size > 0 ? size : info))
                        .font(Theme.sans(13, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(size > 0 ? Theme.text : Theme.muted)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(Theme.sans(10, .semibold))
                        .foregroundStyle(highlighted ? category.color : Theme.faint)
                }
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .help(tr(category.blurb))
            Button { store.setAll(category, state != true) } label: {
                CheckBox(state: state)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .disabled(eligible.isEmpty)
            .accessibilityLabel(tr("Select all") + " · " + tr(category.title))
            .accessibilityAddTraits(state == true ? .isSelected : [])
            .help(tr("Select all") + " · " + tr(category.title))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .background(category.color.opacity(highlighted ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 11))
    }

    @ViewBuilder
    private func detail(size: Int64, info: Int64, count: Int) -> some View {
        let selected = store.selected(in: category).count
        if category == .docker && store.dockerStatus == .notRunning {
            Text("not running")
        } else if category == .docker && store.dockerStatus == .notInstalled {
            Text("not installed")
        } else if selected > 0 {
            Text(trf("%lld selected", selected)).foregroundStyle(category.color)
        } else if size == 0 && info > 0 {
            Text("Info only")
        } else {
            Text(plural(count, .item))
        }
    }
}

// MARK: Stale projects

struct TopItemsCard: View {
    @Environment(Store.self) private var store
    let title: String
    let subtitle: String
    let items: [CleanItem]
    let empty: String
    let route: Route
    let detail: (CleanItem) -> String
    /// Large files are cleaned from their own page, so their rows link there instead of toggling.
    var selectable = true

    var body: some View {
        let stale = items
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr(title))
                        .font(Theme.sans(14, .semibold))
                        .foregroundStyle(Theme.text)
                    Text(tr(subtitle))
                        .font(Theme.sans(12))
                        .foregroundStyle(Theme.muted)
                }
                Spacer()
                Button("View all") { store.route = route }
                    .buttonStyle(.ghost)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Hairline()

            if stale.isEmpty {
                Text(tr(empty))
                    .font(Theme.sans(13))
                    .foregroundStyle(Theme.faint)
                    .frame(maxWidth: .infinity)
                    .frame(height: 72)
            } else {
                ForEach(Array(stale.enumerated()), id: \.element.id) { i, item in
                    if i > 0 { Hairline() }
                    HoverRow {
                        HStack(spacing: 12) {
                            if selectable {
                                CheckBox(state: store.selection.contains(item.id))
                            } else {
                                Image(systemName: NodeKind.forFile(item.url.pathExtension).symbol)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.muted)
                                    .frame(width: 15)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(item.name).font(Theme.sans(13, .medium)).foregroundStyle(Theme.text)
                                    Text(item.kind).font(Theme.mono(11)).foregroundStyle(Theme.faint)
                                }
                                Text(item.location)
                                    .font(Theme.mono(11))
                                    .foregroundStyle(Theme.faint)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Text(detail(item))
                                .font(Theme.sans(12))
                                .foregroundStyle(Theme.muted)
                            Text(Fmt.bytes(item.size))
                                .font(Theme.mono(13, .medium))
                                .foregroundStyle(Theme.text)
                                .frame(width: 80, alignment: .trailing)
                        }
                        .padding(.horizontal, 18)
                        .frame(height: 54)
                    }
                    .onTapGesture { if selectable { store.toggle(item) } else { store.route = route } }
                    .contextMenu { ItemMenu(item: item) }
                    .help(item.reason)
                }
            }
        }
        .card()
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
