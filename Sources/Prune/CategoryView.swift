import SwiftUI

struct CategoryView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Store.self) private var store
    let category: CategoryID
    @State private var query = ""
    @State private var sortKey: SortKey = .size
    @State private var ascending = false
    @FocusState private var searchFocused: Bool

    enum SortKey { case name, date, size }

    private var filtered: [CleanItem] {
        var all = store.items(category)
        if !query.isEmpty {
            all = all.filter {
                $0.name.localizedCaseInsensitiveContains(query) || $0.location.localizedCaseInsensitiveContains(query)
                    || $0.kind.localizedCaseInsensitiveContains(query) || $0.reason.localizedCaseInsensitiveContains(query)
            }
        }
        let sorted: [CleanItem] = switch sortKey {
        case .name: all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .date: all.sorted { ($0.lastActivity ?? .distantPast) < ($1.lastActivity ?? .distantPast) }
        case .size: all.sorted { $0.size < $1.size }
        }
        return ascending ? sorted : sorted.reversed()
    }

    private func sortHeader(_ title: String, _ key: SortKey) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                if sortKey == key { ascending.toggle() } else { sortKey = key; ascending = key == .name }
            }
        } label: {
            HStack(spacing: 4) {
                SectionLabel(text: title)
                if sortKey == key {
                    Image(systemName: "chevron.down")
                        .rotationEffect(.degrees(ascending ? 180 : 0))
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Theme.muted)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        let items = store.items(category)
        let selected = store.selected(in: category)
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: category.title, subtitle: category.blurb) {
                if category == .largeFiles {
                    VolumePicker()
                    if store.items[.largeFiles] != nil {
                        Button { store.findLargeFiles() } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .bold))
                        }
                        .buttonStyle(.secondary)
                        .help(tr("Search again"))
                        .accessibilityLabel(tr("Search again"))
                        .disabled(store.isFindingLargeFiles || store.isMappingDisk)
                    }
                }
                if items.contains(where: \.isStale) {
                    Button(category == .largeFiles || category == .macosInstallers ? "Select old" : "Select stale") { store.selectStale(category) }
                        .buttonStyle(.secondary)
                }
                CleanButton(items: selected)
            }
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .padding(.bottom, 20)

            if category == .largeFiles && store.items[.largeFiles] == nil && !store.isMappingDisk && !store.isFindingLargeFiles {
                largeFilesPrompt
            } else {
                results
            }
        }
    }

    private var largeFilesPrompt: some View {
        VStack(spacing: 12) {
            ToolArtwork(symbol: "doc.text.magnifyingglass", tint: Theme.blue)
                .padding(.bottom, 4)
            Text("Find your largest files")
                .font(Theme.sans(22, .semibold)).foregroundStyle(Theme.text)
            Text(trf("Looks for files over %lld MB. Skips app data, so nothing here breaks an app.", Prefs.largeFileMB))
                .font(Theme.sans(13)).foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 8) {
                Button { store.findLargeFiles() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .bold))
                        Text("Find large files")
                    }
                }
                .buttonStyle(PruneButtonStyle(kind: .primary, height: 36))
                Button("Map the whole disk") { store.mapDisk() }
                    .buttonStyle(PruneButtonStyle(kind: .secondary, height: 36))
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 14)
    }

    private var results: some View {
        let items = store.items(category)
        let selected = store.selected(in: category)
        let visible = filtered
        let total = store.size(category)
        let selectedBytes = selected.reduce(Int64(0)) { $0 + $1.size }
        // Select all covers only what it would tick: check-first items are ticked one by one.
        let removable = items.filter { !$0.reportOnly && !$0.checkFirst }
        let selectedRemovable = selected.filter { !$0.checkFirst }
        let allState: Bool? = selectedRemovable.isEmpty ? false : selectedRemovable.count == removable.count ? true : nil

        return VStack(spacing: 0) {
            if !items.isEmpty {
                HStack(spacing: 16) {
                    IconTile(symbol: category.tileSymbol, color: category.color, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Fmt.bytes(total)).font(Theme.sans(22, .semibold)).monospacedDigit()
                        Text(plural(items.count, .item)).font(Theme.sans(12)).foregroundStyle(Theme.muted)
                    }
                    Spacer(minLength: 8)
                    if total > 0 {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Selected").foregroundStyle(Theme.muted)
                                Spacer()
                                Text(Fmt.bytes(selectedBytes)).fontWeight(.semibold).monospacedDigit()
                                    .contentTransition(.numericText(value: Double(selectedBytes)))
                                    .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: selectedBytes)
                            }
                            .font(Theme.sans(12))
                            ShareTrack(fraction: Double(selectedBytes) / Double(total), tint: category.color)
                        }
                        .frame(maxWidth: 240)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 13).card()
                .padding(.horizontal, 32).padding(.bottom, 12)
            }

            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.faint)
                    TextField("Filter by name or path", text: $query)
                        .textFieldStyle(.plain)
                        .font(Theme.sans(13))
                        .focused($searchFocused)
                    Kbd(keys: "⌘F")
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .frame(maxWidth: searchFocused ? 430 : 340)
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: searchFocused)
                .card(radius: 8, highlighted: searchFocused)
                .background {
                    Button("") { searchFocused = true }
                        .keyboardShortcut("f")
                        .opacity(0)
                }

                Spacer()
                HStack(spacing: 6) {
                    if !query.isEmpty {
                        Text(plural(visible.count, .item)).foregroundStyle(Theme.muted)
                    }
                    if store.reportOnlySize(category) > 0 {
                        Text(trf("%@ not counted", Fmt.bytes(store.reportOnlySize(category))))
                            .foregroundStyle(Theme.muted)
                            .help(tr("Shown for information. Prune does not remove these, so they are not in the reclaimable total."))
                    }
                }
                .font(Theme.mono(12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 14)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button { store.setAll(category, allState != true) } label: {
                        CheckBox(state: allState)
                            .padding(6)                 // a bigger click target than the box itself
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(removable.isEmpty)
                    .accessibilityLabel(tr("Select all"))
                    .accessibilityAddTraits(allState == true ? .isSelected : [])
                    .padding(.leading, -6)
                    sortHeader("Name", .name)
                    Spacer()
                    sortHeader("Last activity", .date).frame(width: 130, alignment: .leading)
                    sortHeader("Frees", .size).frame(width: 110, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .frame(height: 38)
                Hairline()

                if category == .mailAttachments {
                    PhotosTrashCard()
                    Hairline()
                }
                if category == .messageAttachments {
                    MessagesAttachmentsCard()
                    Hairline()
                }
                if category == .messengerCaches {
                    MessengerCacheCard()
                    Hairline()
                }
                if category == .docker && (store.dockerStatus == .notRunning || store.dockerStatus == .notInstalled) {
                    DockerState(status: store.dockerStatus)
                } else if category == .largeFiles && (store.isMappingDisk || store.isFindingLargeFiles) {
                    MappingProgress(title: "Finding large files", boxed: false)
                } else if store.pending.contains(category) && items.isEmpty {
                    SkeletonRows()
                } else if visible.isEmpty {
                    EmptyState(searching: !query.isEmpty)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { i, item in
                                if i > 0 { Hairline() }
                                ItemRow(item: item, selected: store.selection.contains(item.id))
                                    .onTapGesture { store.toggle(item) }
                                    .appear(Double(min(i, 14)) * 0.025)
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                }
            }
            .card()
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 32)
            .padding(.bottom, 28)
        }
    }
}

struct ItemRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(Store.self) private var store
    let item: CleanItem
    let selected: Bool

    var body: some View {
        HoverRow {
            HStack(spacing: 12) {
                if item.reportOnly {
                    // Shown for its size only: no checkbox, the reason line says where to remove it.
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.faint)
                            .frame(width: 15)
                    }
                    .buttonStyle(.plain)
                    .help(tr("Prune only reports this. It is not removed. Click to show it in Finder."))
                    .accessibilityLabel(tr("Reveal in Finder"))
                } else {
                    CheckBox(state: selected)
                }
                Image(systemName: item.category.tileSymbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? item.category.color : Theme.muted)
                    .symbolEffect(.bounce, value: !reduceMotion && selected)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.nameLabel)
                            .font(Theme.sans(13, .medium))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(item.kindLabel)
                            .font(Theme.mono(11))
                            .foregroundStyle(Theme.faint)
                            .lineLimit(1)
                        if item.isStale { Badge(text: item.category == .largeFiles || item.category == .macosInstallers ? "Old" : "Stale", color: Theme.amber) }
                        if let reason = store.failedReasons[item.id] {
                            Badge(text: "Not removed", color: Theme.red)
                                .help(reason)
                        }
                    }
                    // Why it is listed, then where it is. The reason wins when the window is narrow.
                    HStack(spacing: 5) {
                        if !item.reason.isEmpty {
                            Text(verbatim: item.reason)
                                .font(Theme.sans(11.5))
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                                .layoutPriority(1)
                            Text(verbatim: "·").font(Theme.mono(11)).foregroundStyle(Theme.faint)
                        }
                        Text(item.location)
                            .font(Theme.mono(11))
                            .foregroundStyle(Theme.faint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(item.reason.isEmpty ? item.location : item.reason + "\n" + item.location)
                }
                Spacer(minLength: 12)
                Text(Fmt.relative(item.lastActivity))
                    .font(Theme.sans(12))
                    .foregroundStyle(item.isStale ? Theme.amber : Theme.muted)
                    .frame(width: 130, alignment: .leading)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Fmt.bytes(item.size))
                        .font(Theme.mono(13, .medium))
                        .foregroundStyle(Theme.text)
                    if item.shared > 0 {
                        Text(trf("+ %@ shared", Fmt.bytes(item.shared)))
                            .font(Theme.mono(10.5))
                            .foregroundStyle(Theme.faint)
                            .help("These files are hard links that also live elsewhere (for example pnpm's store). Removing this item won't free them.")
                    }
                }
                .frame(width: 110, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
        }
        .background(selected ? Theme.text.opacity(0.045) : .clear)
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(Theme.text).frame(width: 3, height: 28).allowsHitTesting(false)
                    .transition(.scale(scale: 0.35).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: selected)
        .contextMenu { ItemMenu(item: item) }
    }
}

/// Right-click menu of a scanned item, shared by the category lists and the overview cards.
struct ItemMenu: View {
    @Environment(Store.self) private var store
    let item: CleanItem

    var body: some View {
        if item.url.isFileURL && FileManager.default.fileExists(atPath: item.url.path) {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
            Divider()
        }
        // Report-only rows are never cleaned anyway, so excluding one only hides it.
        Button(item.reportOnly ? "Never Show This" : "Never Clean This") { store.exclude([item.url]) }
        if let project = item.projectFolder {
            Button("Never Clean This Project") { store.exclude([project]) }
        }
    }
}

private struct SkeletonRows: View {
    @State private var pulse = false
    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<6, id: \.self) { i in
                if i > 0 { Hairline() }
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 4).fill(Theme.hover).frame(width: 15, height: 15)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(Theme.hover).frame(width: 160, height: 10)
                        RoundedRectangle(cornerRadius: 3).fill(Theme.hover).frame(width: 260, height: 8)
                    }
                    Spacer()
                    RoundedRectangle(cornerRadius: 3).fill(Theme.hover).frame(width: 60, height: 10)
                }
                .padding(.horizontal, 16)
                .frame(height: 56)
            }
            Spacer(minLength: 0)
        }
        // A highlight sweeps across the placeholders, left to right.
        .overlay {
            GeometryReader { geo in
                LinearGradient(colors: [.clear, Theme.text.opacity(0.08), .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.5)
                    .offset(x: pulse ? geo.size.width : -geo.size.width * 0.5)
            }
            .allowsHitTesting(false)
            .clipped()
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: false)) { pulse = true }
        }
    }
}

private struct DockerState: View {
    @Environment(Store.self) private var store
    let status: DockerStatus

    var body: some View {
        VStack(spacing: 10) {
            IconTile(symbol: "server.rack", color: Theme.cyan, size: 44)
            Text(status == .notInstalled ? "Docker isn't installed" : "Docker isn't running")
                .font(Theme.sans(14, .semibold))
                .foregroundStyle(Theme.text)
            Text(status == .notInstalled
                 ? "Install Docker Desktop or OrbStack and Prune will find its images and caches."
                 : "Start Docker so Prune can measure images, build cache and volumes.")
                .font(Theme.sans(13))
                .foregroundStyle(Theme.muted)
            if status == .notRunning {
                HStack(spacing: 8) {
                    Button("Start Docker") { Self.launchDocker() }
                        .buttonStyle(.secondary)
                    Button("Check again") { store.scan() }
                        .buttonStyle(.primary)
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 14)
    }

    static func launchDocker() {
        for id in ["com.docker.docker", "dev.kdrag0n.MacVirt"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
                return
            }
        }
    }
}

private struct EmptyState: View {
    let searching: Bool
    var body: some View {
        VStack(spacing: 10) {
            ToolArtwork(symbol: searching ? "magnifyingglass" : "checkmark", tint: Theme.green)
            Text(searching ? "No matches" : "Nothing to clean here")
                .font(Theme.sans(14, .semibold))
                .foregroundStyle(Theme.text)
            Text(searching ? "Try a different name or path." : "This category is already tidy.")
                .font(Theme.sans(13))
                .foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 60)
    }
}

/// Messengers keep regenerable caches; databases, local storage and downloaded files stay untouched.
private struct MessengerCacheCard: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "exclamationmark.triangle", color: Theme.amber, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Caches will download again")
                    .font(Theme.sans(13, .semibold)).foregroundStyle(Theme.text)
                Text("Media and web caches come back from the server when you open the app. Quit each app before cleaning. Telegram secret-chat media can't be restored. Messages, databases and logins are not touched.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct MessagesAttachmentsCard: View {
    private var attachmentsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Messages/Attachments")
    }

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "exclamationmark.triangle", color: Theme.amber, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Shown for information only")
                    .font(Theme.sans(13, .semibold)).foregroundStyle(Theme.text)
                Text("Removing files here deletes them from your Messages chats. Prune only shows their size; open in Finder to review.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Open in Finder") {
                let url = attachmentsURL
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.open(url)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
                }
            }
            .buttonStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct PhotosTrashCard: View {
    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "photo.on.rectangle", color: Theme.pink, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Photos keeps deleted pictures for 30 days")
                    .font(Theme.sans(13, .semibold)).foregroundStyle(Theme.text)
                Text("Open Photos › Recently Deleted and choose Delete All to free that space now.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.muted)
            }
            Spacer()
            Button("Open Photos") {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") {
                    NSWorkspace.shared.openApplication(at: url, configuration: .init())
                }
            }
            .buttonStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
