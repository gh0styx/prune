import SwiftUI

extension Store {
    // MARK: Permissions

    /// True when every permission the scans need is granted. Otherwise opens the permissions gate
    /// and remembers `action` so it can run as soon as the user comes back with access granted.
    func requirePermissions(for action: GatedAction) -> Bool {
        if AppPermissions.allGranted { return true }
        gatedAction = action
        return false
    }

    /// Called when the app becomes active again: runs the waiting action if access is now granted.
    func resumeGatedAction() {
        guard let action = gatedAction, AppPermissions.allGranted else { return }
        gatedAction = nil
        switch action {
        case .scan: scan()
        case .map: mapDisk()
        case .largeFiles: findLargeFiles()
        case .ruleReview(let id): openRuleReview(id)
        }
    }

    // MARK: Scan

    /// One scan: junk categories first (seconds), then the disk map when it is enabled or already exists.
    func scan(scheduled: Bool = false) {
        // A scan started while files are being moved would list items that are about to disappear.
        guard !isScanning, !isCleaning else { return }
        // Manual scans wait for the permissions they need; scheduled ones are skipped until access is granted.
        if scheduled { guard AppPermissions.allGranted else { return } }
        else if !requirePermissions(for: .scan) { return }
        scheduledRun = scheduled
        // An open confirmation lists what the previous scan found.
        confirming = nil
        // A new scan replaces the lists and the selection a rule review stands on.
        closeRuleReview()
        refreshExclusions()
        if !scheduled {
            // A manual scan restarts the schedule clock and is the moment to ask for notifications.
            Prefs.set(Date(), Prefs.Key.lastScheduledScan)
            Notifier.shared.requestPermissionIfNeeded()
        }
        // Only what this user sees gets scanned: developer categories are skipped entirely
        // unless developer mode is on.
        let visible = Set(junkCategories)
        pending.formUnion(visible)
        scanStarted = Date()
        let progress = ScanProgress()
        let scanner: Scanner = {
            var s = Scanner()
            s.progress = progress
            return s
        }()
        Task {
            while isScanning {
                scanLive = progress.snapshot
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        let docker: Task<Void, Never>? = !visible.contains(.docker) ? nil : Task {
            let result = await Task.detached(priority: .userInitiated) { scanner.scanDocker() }.value
            dockerStatus = result.status
            apply([.docker], result.items)
        }
        let allJobs = Catalog.jobs(scanner: scanner)
        let jobs = allJobs.filter { cats, _ in cats.contains { visible.contains($0) } }
        Task {
            await withTaskGroup(of: ([CategoryID], [CleanItem]).self) { group in
                for (cats, job) in jobs {
                    group.addTask {
                        let result = await Task.detached(priority: .userInitiated) { job() }.value
                        return (cats, result)
                    }
                }
                for await (cats, result) in group {
                    apply(cats, result)
                }
            }
            // The scan is finished, and its total announced, only once Docker has answered too.
            await docker?.value
            lastScan = Date()
            disk = .current()
            notifyScanFinished()
            scheduledRun = false
        }
    }

    // MARK: Disk map

    /// Finds large files only (no full map): quick, its own button on the Large files page.
    func findLargeFiles() {
        guard !isFindingLargeFiles, !isMappingDisk else { return }
        // Without Full Disk Access the list would silently miss protected folders, like every other scan.
        guard requirePermissions(for: .largeFiles) else { return }
        refreshExclusions()
        isFindingLargeFiles = true
        let progress = ScanProgress()
        let generation = beginDiskScan(progress)
        let root = mapVolume?.url ?? FileManager.default.homeDirectoryForCurrentUser
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                LargeFileScanner.scan(root: root, progress: progress)
            }.value
            finishDiskScan(generation) {
                items[.largeFiles] = found.filter { Trasher.isSafe($0.url) && !isIgnored($0) }
            }
        }
    }

    /// Switches Space / Large files to another disk and maps it.
    func selectVolume(_ volume: Volume) {
        let target: Volume? = volume.isBoot ? nil : volume
        guard target?.id != mapVolume?.id else { return }
        diskScanGeneration = UUID()
        mapProgress = (0, "")
        mapVolume = target
        tree = nil
        spaceFocus = nil
        items[.largeFiles] = nil
        mapDisk()
    }

    /// Lists the mounted disks off the main thread. A network share that stopped answering can block that call
    /// for minutes; after a few seconds the list on screen stays as it was and the stuck call finishes on its own.
    /// Only one listing runs at a time, so a stuck share does not pile up waiting threads.
    func refreshVolumes() {
        disk = .current()
        guard !isListingVolumes else { return }
        isListingVolumes = true
        // Taken now, not when the task starts: a disk picked after this call is not judged by this listing.
        let shown = mapVolume?.id
        Task {
            await refreshVolumesNow(shownAtStart: shown)
            isListingVolumes = false
        }
    }

    /// One listing, awaited. Returns false when the disks did not answer in time (nothing on screen changes).
    @discardableResult
    func refreshVolumesNow(timeout: TimeInterval = 5, shownAtStart: String?? = nil) async -> Bool {
        let shownAtStart = shownAtStart ?? mapVolume?.id
        guard let list = await Bounded.run(timeout: timeout, { Volume.all() }) else { return false }
        volumes = list
        disk = .current()
        // The disk on screen was ejected or unplugged: drop its map and go back to the startup disk. Only when it
        // was already on screen when the listing started: a disk picked meanwhile may be newer than the list.
        if let shown = mapVolume, shown.id == shownAtStart, !list.contains(where: { $0.id == shown.id }) {
            diskScanGeneration = UUID()
            mapVolume = nil
            tree = nil
            spaceFocus = nil
            items[.largeFiles] = nil
        }
        return true
    }

    func mapDisk() {
        // Both scans write items[.largeFiles] and the same pending flag, so they never run together.
        guard !isMappingDisk, !isFindingLargeFiles else { return }
        guard requirePermissions(for: .map) else { return }
        refreshExclusions()
        isMappingDisk = true
        let progress = ScanProgress()
        let generation = beginDiskScan(progress)
        let used = DiskInfo.current().used
        let volume = mapVolume
        Task {
            let result = await Task.detached(priority: .utility) {
                if let volume {
                    var scanner = DiskScanner(progress: progress)
                    scanner.volumeRoot = volume.url
                    return scanner.scan(volume: volume)
                }
                return DiskScanner(progress: progress).scan(diskUsed: used)
            }.value
            finishDiskScan(generation) {
                tree = result.root
                spaceFocus = volume != nil ? result.root
                    : (result.root.children.first { $0.url?.path == FileManager.default.homeDirectoryForCurrentUser.path } ?? result.root)
                items[.largeFiles] = result.largeFiles.filter { !isIgnored($0) }
                lastMap = Date()
                treeVersion += 1
            }
        }
    }

    private func beginDiskScan(_ progress: ScanProgress) -> UUID {
        let generation = UUID()
        diskScanGeneration = generation
        pending.insert(.largeFiles)
        mapProgress = (0, "")
        Task {
            while diskScanGeneration == generation && (isMappingDisk || isFindingLargeFiles) {
                mapProgress = progress.snapshot
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        return generation
    }

    private func finishDiskScan(_ generation: UUID, applyResult: () -> Void) {
        withAnimation(.snappy(duration: 0.5)) {
            isMappingDisk = false
            isFindingLargeFiles = false
            pending.remove(.largeFiles)
            if diskScanGeneration == generation {
                applyResult()
            } else {
                // A volume switch queued a map for the new selection while this scan was running.
                mapDisk()
            }
        }
    }

    func focus(_ node: DiskNode) {
        withAnimation(.snappy(duration: 0.35)) { spaceFocus = node }
    }

    func apply(_ cats: [CategoryID], _ result: [CleanItem]) {
        withAnimation(.snappy(duration: 0.5)) {
            for c in cats {
                let list = result.filter { $0.category == c && ($0.command != nil || $0.reportOnly || $0.checkFirst || Trasher.isSafe($0.url)) && !isIgnored($0) }
                    .sorted { $0.size > $1.size }
                selection.subtract(items(c).map(\.id))
                // "Not removed" marks belong to the previous scan.
                for item in items(c) { failedReasons[item.id] = nil }
                items[c] = list
                selection.formUnion(list.filter { !$0.reportOnly && !$0.checkFirst && c.selectedByDefault($0) }.map(\.id))
                pending.remove(c)
            }
        }
    }

    // MARK: Selection

    func toggle(_ item: CleanItem) {
        // Report-only items (VM disks, simulator runtimes, logs) can't be selected: Prune doesn't remove them.
        guard !item.reportOnly else { return }
        if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
    }

    func setAll(_ c: CategoryID, _ on: Bool) {
        // "Select all" leaves the check-first items alone: they are ticked one by one.
        let ids = items(c).filter { !$0.reportOnly && !$0.checkFirst }.map(\.id)
        if on { selection.formUnion(ids) } else { selection.subtract(ids) }
    }

    func selectStale(_ c: CategoryID) {
        selection.subtract(items(c).map(\.id))
        selection.formUnion(items(c).filter { $0.isStale && !$0.reportOnly && !$0.checkFirst }.map(\.id))
    }

}
